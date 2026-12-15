import Foundation
import XCTest
@testable import TailTuneProtocol

final class MetadataReachabilityTests: XCTestCase {
  func testAddressChangeAndSameAddressNewBLESessionRefresh() {
    var hint = MetadataEndpointHint()
    let session = UUID()
    XCTAssertTrue(hint.update(session: session, host: "192.168.1.10", port: nil, status: nil))
    XCTAssertFalse(hint.update(session: session, host: "192.168.1.10", port: nil, status: nil))
    XCTAssertTrue(hint.update(session: session, host: "192.168.1.22", port: 48332, status: "listening"))
    XCTAssertEqual(hint.candidates(savedHost: "192.168.1.10"), ["192.168.1.22", "192.168.1.10"])
    XCTAssertTrue(hint.update(session: UUID(), host: "192.168.1.22", port: 48332, status: "listening"))
    XCTAssertEqual(hint.candidates(savedHost: "192.168.1.22"), ["192.168.1.22"])
  }

  func testEndpointRejectsPublicAddressOrUnexpectedPortAndReportsListenerLoss() {
    var hint = MetadataEndpointHint()
    let session = UUID()
    XCTAssertTrue(hint.update(session: session, host: "10.0.0.3", port: 48332, status: "listening"))
    XCTAssertTrue(hint.update(session: session, host: "10.0.0.3", port: 22, status: "noAddress"))
    XCTAssertNil(hint.host)
    XCTAssertEqual(hint.serverStatus, "noAddress")
    _ = hint.update(session: session, host: "8.8.8.8", port: 48332, status: nil)
    XCTAssertEqual(hint.candidates(savedHost: "10.0.0.2"), ["10.0.0.2"])
  }

  func testPINLeadingZeroAndVerifiedCredentialSurviveEncodingAndAddressChange() throws {
    let fingerprint = String(repeating: "a", count: 64)
    let id = try XCTUnwrap(MetadataPairingID(code: "TT14P.192.168.1.22:48332:\(fingerprint)"))
    XCTAssertTrue(MetadataPairingID.validPIN("0042"))
    XCTAssertFalse(MetadataPairingID.validPIN("42"))
    XCTAssertFalse(MetadataPairingID.validPIN("００４２"))
    XCTAssertNil(MetadataPair(host: id.host, pin: id.pin, token: "0042"))
    var pair = try XCTUnwrap(MetadataPair(host: id.host, pin: id.pin, token: String(repeating: "a", count: 43)))
    pair.host = "192.168.1.25"
    XCTAssertEqual(try JSONDecoder().decode(MetadataPair.self, from: JSONEncoder().encode(pair)), pair)
  }

  func testTLSMigrationKeepsArtworkNamespaceOnlyWithSameVerifiedCredential() throws {
    let oldPin = String(repeating: "a", count: 64)
    let newPin = String(repeating: "b", count: 64)
    let token = String(repeating: "x", count: 43)
    let old = try XCTUnwrap(MetadataPair(host: "10.0.0.2", pin: oldPin, token: token))
    var renewed = try XCTUnwrap(MetadataPair(host: "10.0.0.3", pin: newPin, token: token))
    renewed.preserveCache(from: old)
    let stored = try JSONDecoder().decode(MetadataPair.self, from: JSONEncoder().encode(renewed))
    XCTAssertEqual(stored.pin, newPin)
    XCTAssertEqual(stored.cacheAuthority, oldPin)
    var different = try XCTUnwrap(MetadataPair(host: "10.0.0.3", pin: newPin, token: String(repeating: "y", count: 43)))
    different.preserveCache(from: old)
    XCTAssertEqual(different.cacheAuthority, newPin)
  }

  func testTLSAndATSFailuresKeepTheirSpecificDiagnostic() {
    let ats = MetadataConnectionIssue.tls(URLError(.appTransportSecurityRequiresSecureConnection))
    let tls = MetadataConnectionIssue.tls(URLError(.serverCertificateUntrusted))
    XCTAssertEqual(ats.map { MetadataConnectionIssue.label($0) }, "iOS App Transport Security rejected the connection")
    XCTAssertEqual(tls.map { MetadataConnectionIssue.label($0) }, "TLS validation failed")
    XCTAssertNil(MetadataConnectionIssue.tls(URLError(.timedOut)))
    XCTAssertEqual(MetadataConnectionIssue.label(URLError(.timedOut)), "Wi-Fi request timed out")
  }

  func testDistinguishesClosedAndRateLimitedPairingWindows() {
    XCTAssertEqual(MetadataConnectionIssue.label(MetadataConnectionIssue.pairingRejection(window: nil)), "Pairing window closed")
    XCTAssertEqual(MetadataConnectionIssue.label(MetadataConnectionIssue.pairingRejection(window: "locked")), "Pairing is rate-limited")
  }

  func testSeparatesPermissionAuthenticationAndTransportFailures() {
    XCTAssertEqual(MetadataReachability.failure(MetadataError.permissionDenied), .permissionDenied)
    XCTAssertEqual(MetadataReachability.failure(MetadataError.identityMismatch), .authenticationFailed)
    XCTAssertEqual(MetadataReachability.failure(MetadataError.unauthorized), .authenticationFailed)
    XCTAssertEqual(MetadataReachability.failure(URLError(.cannotConnectToHost)), .unreachable)
  }
}
