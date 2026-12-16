import CryptoKit
import Foundation
import Network
import Security

enum MetadataKeychain {
  private static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "dev.mahimn.tailtuneble.metadata",
    kSecAttrAccount as String: "samsung"
  ]

  static func load() -> MetadataPair? {
    var request = query
    request[kSecReturnData as String] = true
    var result: CFTypeRef?
    guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return try? JSONDecoder().decode(MetadataPair.self, from: data)
  }

  static func save(_ pair: MetadataPair) throws {
    let data = try JSONEncoder().encode(pair)
    let value = [kSecValueData as String: data]
    let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw MetadataError.unavailable }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw MetadataError.unavailable }
  }

  static func forget() -> Bool {
    let status = SecItemDelete(query as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }
}

func metadataHash(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@MainActor
final class MetadataConnection {
  private let host: String
  private let pin: String
  private let authorization: String
  private var request: MetadataTLSRequest?

  convenience init(pair: MetadataPair) {
    self.init(host: pair.host, pin: pair.pin, authorization: "Bearer \(pair.token)")
  }

  init(host: String, pin: String, authorization: String) {
    self.host = host
    self.pin = pin
    self.authorization = authorization
  }

  func close() { request?.cancel() }

  func get(
    _ path: String, limit: Int, etag: String? = nil, method: String = "GET", pairingHeaders: [String: String] = [:]
  ) async throws -> (Int, Data) {
    guard MetadataPair.privateHost(host), MetadataPair.hash(pin), request == nil else {
      throw MetadataError.unavailable
    }
    var headers = [
      "Host": "\(host):\(MetadataPair.port)", "Connection": "close", "Content-Length": "0",
      "Accept-Encoding": "identity"
    ]
    if !authorization.isEmpty { headers["Authorization"] = authorization }
    if let etag { headers["If-None-Match"] = etag }
    for (key, value) in pairingHeaders { headers[key] = value }
    let message = "\(method) \(path) HTTP/1.1\r\n" +
      headers.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
    let operation = MetadataTLSRequest(host: host, pin: pin, limit: limit)
    request = operation
    defer { request = nil }
    let response = try await operation.send(Data(message.utf8))
    switch response.status {
    case 200, 304, 404: return (response.status, response.body)
    case 401: throw MetadataError.unauthorized
    case 403: throw MetadataError.pairingClosed
    case 409: throw MetadataError.changed
    case 429: throw MetadataConnectionIssue.pairingRejection(window: response.headers["x-tailtune-pairing-state"])
    default: throw MetadataError.unavailable
    }
  }
}

private final class MetadataTLSRequest: @unchecked Sendable {
  private let queue = DispatchQueue(label: "TailTune metadata TLS")
  private let connection: NWConnection
  private let verification = Verification()

  private final class Verification: @unchecked Sendable {
    var failure: MetadataError?
  }
  private var result: CheckedContinuation<MetadataHTTPResponse, Error>?
  private var deadline: DispatchWorkItem?
  private var cancelled = false
  private var sent = false
  private var reader: MetadataHTTPReader

  init(host: String, pin: String, limit: Int) {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
    reader = MetadataHTTPReader(limit: limit)
    let verification = self.verification
    sec_protocol_options_set_verify_block(options, { _, reference, complete in
      let trust = sec_trust_copy_ref(reference).takeRetainedValue()
      SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
      SecTrustSetNetworkFetchAllowed(trust, false)
      // The expected certificate comes from remembered credentials or the SRP-bound
      // BLE bootstrap. An IP address is only a route to that device.
      guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
            MetadataCertificateIdentity.matches(pin, certificate: SecCertificateCopyData(leaf) as Data) else {
        verification.failure = .identityMismatch
        complete(false)
        return
      }
      var anchored: SecTrust?
      let accepted = SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &anchored) == errSecSuccess
        && anchored.map {
          SecTrustSetAnchorCertificates($0, [leaf] as CFArray) == errSecSuccess
            && SecTrustSetAnchorCertificatesOnly($0, true) == errSecSuccess
            && SecTrustSetNetworkFetchAllowed($0, false) == errSecSuccess
            && SecTrustEvaluateWithError($0, nil)
        } == true
      if !accepted { verification.failure = .tlsTrustFailure }
      complete(accepted)
    }, queue)
    let parameters = NWParameters(tls: tls)
    parameters.prohibitedInterfaceTypes = [.cellular]
    connection = NWConnection(host: NWEndpoint.Host(host), port: 48332, using: parameters)
  }

  func send(_ message: Data) async throws -> MetadataHTTPResponse {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        queue.async { [self] in
          if cancelled { continuation.resume(throwing: CancellationError()); return }
          result = continuation
          let timeout = DispatchWorkItem { [weak self] in
            self?.finish(.failure(URLError(.timedOut)))
          }
          deadline = timeout
          queue.asyncAfter(deadline: .now() + 22, execute: timeout)
          connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
              guard !self.sent else { return }
              self.sent = true
              self.connection.send(content: message, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error { self.finish(.failure(error)) }
                else { self.receive() }
              })
            case .waiting(let error):
              if self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                self.finish(.failure(MetadataError.permissionDenied))
              } else if let error = self.certificateError(error) {
                self.finish(.failure(error))
              }
            case .failed(let error):
              self.finish(.failure(self.certificateError(error).map { $0 as Error } ?? error))
            case .cancelled:
              self.finish(.failure(CancellationError()))
            default: break
            }
          }
          connection.start(queue: queue)
        }
      }
    } onCancel: {
      self.cancel()
    }
  }

  func cancel() {
    queue.async { [self] in
      cancelled = true
      finish(.failure(CancellationError()))
    }
  }

  private func certificateError(_ error: NWError) -> MetadataError? {
    if let failure = verification.failure { return failure }
    if case .tls = error { return .tlsTrustFailure }
    return nil
  }

  private func receive() {
    guard result != nil else { return }
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
      guard let self, self.result != nil else { return }
      do {
        if let error { throw error }
        if let response = try self.reader.append(data ?? Data()) {
          self.finish(.success(response))
        } else if complete {
          self.finish(.failure(MetadataError.invalidData))
        } else {
          self.receive()
        }
      } catch {
        self.finish(.failure(error))
      }
    }
  }

  private func finish(_ value: Result<MetadataHTTPResponse, Error>) {
    guard let continuation = result else { return }
    result = nil
    deadline?.cancel()
    deadline = nil
    connection.stateUpdateHandler = nil
    connection.cancel()
    continuation.resume(with: value)
  }
}
