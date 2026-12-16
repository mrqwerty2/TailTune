import Crypto
import Foundation

enum MetadataCertificateIdentity {
  static func matches(_ fingerprint: String, certificate: Data) -> Bool {
    MetadataPair.hash(fingerprint) &&
      SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined() == fingerprint
  }
}

struct MetadataHTTPResponse: Sendable {
  let status: Int
  let headers: [String: String]
  let body: Data
}

/// Samsung serves fixed-length HTTP/1.1 responses and closes each connection.
struct MetadataHTTPReader {
  private static let headerLimit = 8192
  private let limit: Int
  private var buffer = Data()
  private var responseHead: (status: Int, headers: [String: String], length: Int)?

  init(limit: Int) { self.limit = limit }

  mutating func append(_ bytes: Data) throws -> MetadataHTTPResponse? {
    guard buffer.count + bytes.count <= limit + Self.headerLimit else { throw MetadataError.invalidData }
    buffer.append(bytes)
    if responseHead == nil {
      guard let end = buffer.range(of: Data([13, 10, 13, 10])) else {
        if buffer.count >= Self.headerLimit { throw MetadataError.invalidData }
        return nil
      }
      guard end.upperBound - buffer.startIndex <= Self.headerLimit,
            let text = String(data: buffer[..<end.lowerBound], encoding: .ascii) else {
        throw MetadataError.invalidData
      }
      let lines = text.components(separatedBy: "\r\n")
      let status = lines[0].split(separator: " ", maxSplits: 2)
      guard status.count >= 2, status[0] == "HTTP/1.1", let code = Int(status[1]),
            (200...599).contains(code) else { throw MetadataError.invalidData }
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { throw MetadataError.invalidData }
        let key = line[..<colon].lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard headers.updateValue(value, forKey: key) == nil else { throw MetadataError.invalidData }
      }
      guard headers["transfer-encoding"] == nil,
            let raw = headers["content-length"], let length = Int(raw),
            (0...limit).contains(length) else { throw MetadataError.invalidData }
      responseHead = (code, headers, length)
      buffer.removeSubrange(..<end.upperBound)
    }
    guard let head = responseHead, buffer.count <= head.length else { throw MetadataError.invalidData }
    guard buffer.count == head.length else { return nil }
    return MetadataHTTPResponse(status: head.status, headers: head.headers, body: buffer)
  }
}
