import CryptoKit
import Foundation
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
  let pin: String

  init(pin: String) { self.pin = pin }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          let trust = challenge.protectionSpace.serverTrust,
          let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
          metadataHash(SecCertificateCopyData(certificate) as Data) == pin else {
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
  private let pair: MetadataPair
  private let session: URLSession

  init(pair: MetadataPair) {
    self.pair = pair
    let configuration = URLSessionConfiguration.ephemeral
    configuration.allowsCellularAccess = false
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 22
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 1
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    session = URLSession(configuration: configuration, delegate: MetadataTrust(pin: pair.pin), delegateQueue: nil)
  }

  func close() { session.invalidateAndCancel() }

  func get(_ path: String, limit: Int, etag: String? = nil) async throws -> (Int, Data) {
    guard MetadataPair.privateHost(pair.host),
          let url = URL(string: "https://\(pair.host):\(MetadataPair.port)\(path)") else {
      throw MetadataError.unavailable
    }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
    if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
    let (bytes, response) = try await session.bytes(for: request)
    guard let response = response as? HTTPURLResponse else { throw MetadataError.invalidData }
    switch response.statusCode {
    case 304, 404: return (response.statusCode, Data())
    case 401: throw MetadataError.unauthorized
    case 409: throw MetadataError.changed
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
}
