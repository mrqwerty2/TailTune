import Foundation
import XCTest
@testable import TailTuneProtocol

final class MetadataTransportTests: XCTestCase {
  func testCertificateIdentityMatchesExactBytesAndRejectsAnIncorrectPin() {
    let leaf = Data("abc".utf8)
    let fingerprint = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    XCTAssertTrue(MetadataCertificateIdentity.matches(fingerprint, certificate: leaf))
    XCTAssertFalse(MetadataCertificateIdentity.matches(fingerprint, certificate: Data("abd".utf8)))
    XCTAssertFalse(MetadataCertificateIdentity.matches(fingerprint.uppercased(), certificate: leaf))
  }

  func testDHCPChangeRetainsPinAndStaleIdentityRequiresCredentialReplacement() throws {
    let fingerprint = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let token = String(repeating: "a", count: 43)
    var saved = try XCTUnwrap(MetadataPair(host: "192.168.1.8", pin: fingerprint, token: token))
    saved.host = "192.168.1.10"
    XCTAssertTrue(MetadataCertificateIdentity.matches(saved.pin, certificate: Data("abc".utf8)))
    let wrongPin = String(repeating: "b", count: 64)
    let stale = try XCTUnwrap(MetadataPair(host: saved.host, pin: wrongPin, token: token))
    XCTAssertFalse(MetadataCertificateIdentity.matches(stale.pin, certificate: Data("abc".utf8)))
    var replacement = saved
    replacement.preserveCache(from: stale)
    XCTAssertEqual(replacement.cacheAuthority, stale.cacheAuthority)
    XCTAssertTrue(MetadataCertificateIdentity.matches(replacement.pin, certificate: Data("abc".utf8)))
  }

  func testReadsSplitHeadersAndBodyAndPreservesAuthenticationStatus() throws {
    var reader = MetadataHTTPReader(limit: 3)
    XCTAssertNil(try reader.append(Data("HTTP/1.1 200 OK\r\nContent-L".utf8)))
    XCTAssertNil(try reader.append(Data("ength: 3\r\n\r\na".utf8)))
    let response = try XCTUnwrap(reader.append(Data("bc".utf8)))
    XCTAssertEqual(response.status, 200)
    XCTAssertEqual(response.body, Data("abc".utf8))

    var unauthorized = MetadataHTTPReader(limit: 0)
    XCTAssertEqual(try unauthorized.append(Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n".utf8))?.status, 401)
  }

  func testRejectsOversizedAndAmbiguousResponses() {
    for raw in [
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\na",
      "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\na",
      "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nab"
    ] {
      var reader = MetadataHTTPReader(limit: 1)
      XCTAssertThrowsError(try reader.append(Data(raw.utf8)))
    }
  }
}
