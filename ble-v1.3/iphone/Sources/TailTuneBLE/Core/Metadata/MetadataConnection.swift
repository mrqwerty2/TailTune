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

private final class MetadataTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let host: String
  let pin: String
  private let lock = NSLock()
  private var failure: MetadataError?
  var trustFailure: MetadataError? { lock.withLock { failure } }

  init(host: String, pin: String) {
    self.host = host
    self.pin = pin
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          challenge.protectionSpace.host == host,
          let trust = challenge.protectionSpace.serverTrust,
          let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
          metadataHash(SecCertificateCopyData(certificate) as Data) == pin else {
      lock.withLock { failure = .identityMismatch }
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    // The out-of-band fingerprint authenticates this leaf across DHCP changes.
    // Verify that exact self-signed certificate as the only anchor before sending credentials.
    guard SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
          SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
          SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
          SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
          SecTrustEvaluateWithError(trust, nil) else {
      lock.withLock { failure = .tlsTrustFailure }
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

final class MetadataConnection {
  private let host: String
  private let authorization: String
  private let trust: MetadataTrust
  private let session: URLSession

  convenience init(pair: MetadataPair) {
    self.init(host: pair.host, pin: pair.pin, authorization: "Bearer \(pair.token)")
  }

  init(host: String, pin: String, authorization: String) {
    self.host = host
    self.authorization = authorization
    trust = MetadataTrust(host: host, pin: pin)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.allowsCellularAccess = false
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 22
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 1
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
  }

  func close() { session.invalidateAndCancel() }

  func get(
    _ path: String, limit: Int, etag: String? = nil, method: String = "GET", pairingHeaders: [String: String] = [:]
  ) async throws -> (Int, Data) {
    guard MetadataPair.privateHost(host),
          let url = URL(string: "https://\(host):\(MetadataPair.port)\(path)") else {
      throw MetadataError.unavailable
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
    for (key, value) in pairingHeaders { request.setValue(value, forHTTPHeaderField: key) }
    let (bytes, response): (URLSession.AsyncBytes, URLResponse)
    do {
      (bytes, response) = try await session.bytes(for: request)
    } catch {
      try Task.checkCancellation()
      if let trustFailure = trust.trustFailure { throw trustFailure }
      if let tlsError = MetadataConnectionIssue.tls(error) { throw tlsError }
      if await Self.localNetworkDenied(host: host) { throw MetadataError.permissionDenied }
      throw error
    }
    guard let response = response as? HTTPURLResponse else { throw MetadataError.invalidData }
    switch response.statusCode {
    case 304, 404: return (response.statusCode, Data())
    case 401: throw MetadataError.unauthorized
    case 403: throw MetadataError.pairingClosed
    case 409: throw MetadataError.changed
    case 429: throw MetadataConnectionIssue.pairingRejection(
      window: response.value(forHTTPHeaderField: "X-TailTune-Pairing-State")
    )
    case 200: break
    default: throw MetadataError.unavailable
    }
    guard response.expectedContentLength <= Int64(limit) else { throw MetadataError.invalidData }
    var data = Data()
    if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
    for try await byte in bytes {
      guard data.count < limit else { throw MetadataError.invalidData }
      data.append(byte)
    }
    guard response.expectedContentLength < 0 || Int64(data.count) == response.expectedContentLength
    else { throw MetadataError.invalidData }
    return (200, data)
  }

  private static func localNetworkDenied(host: String) async -> Bool {
    // Apple exposes this reason on a connection's path, not on the general Wi-Fi monitor.
    await withCheckedContinuation { continuation in
      let queue = DispatchQueue(label: "TailTune Local Network permission")
      let connection = NWConnection(host: NWEndpoint.Host(host), port: 48332, using: .tcp)
      let result = PermissionProbe(connection: connection, continuation: continuation)
      connection.stateUpdateHandler = { [weak result] state in
        guard let result else { return }
        switch state {
        case .waiting:
          if result.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            result.finish(denied: true)
          }
        case .ready, .failed, .cancelled:
          result.finish(denied: false)
        default: break
        }
      }
      queue.asyncAfter(deadline: .now() + 2) { result.finish(denied: false) }
      connection.start(queue: queue)
    }
  }
}

private final class PermissionProbe: @unchecked Sendable {
  let connection: NWConnection
  private var continuation: CheckedContinuation<Bool, Never>?

  init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
    self.connection = connection
    self.continuation = continuation
  }

  // Both the deadline and the connection callback run on the same serial queue.
  func finish(denied: Bool) {
    guard let continuation else { return }
    self.continuation = nil
    connection.stateUpdateHandler = nil
    connection.cancel()
    continuation.resume(returning: denied)
  }
}
