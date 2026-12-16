import Foundation
import SRP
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
    let challenge = String(repeating: "c", count: 43)
    let id = try MetadataPairingID(bootstrap: Data("1:192.168.1.22:48332:\(fingerprint):\(challenge)".utf8))
    XCTAssertEqual(id.challenge, challenge)
    XCTAssertTrue(MetadataPairingID.validPIN("000042"))
    XCTAssertTrue(MetadataPairingID.validPIN("00042"))
    XCTAssertFalse(MetadataPairingID.validPIN("0000042"))
    XCTAssertTrue(MetadataPairingID.validPIN("0042"))
    XCTAssertFalse(MetadataPairingID.validPIN("42"))
    XCTAssertFalse(MetadataPairingID.validPIN("００４２"))
    XCTAssertNil(MetadataPair(host: id.host, pin: id.pin, token: "0042"))
    var pair = try XCTUnwrap(MetadataPair(host: id.host, pin: id.pin, token: String(repeating: "a", count: 43)))
    pair.host = "192.168.1.25"
    XCTAssertEqual(try JSONDecoder().decode(MetadataPair.self, from: JSONEncoder().encode(pair)), pair)
  }

  func testProtectedBootstrapRejectsMissingChallengeAndInvalidEndpoint() {
    let fingerprint = String(repeating: "a", count: 64)
    let challenge = String(repeating: "c", count: 43)
    for bootstrap in [
      "1:192.168.1.22:48332:\(fingerprint)",
      "1:192.168.1.22:443:\(fingerprint):\(challenge)",
      "1:8.8.8.8:48332:\(fingerprint):\(challenge)",
      "2:192.168.1.22:48332:\(fingerprint):\(challenge)"
    ] {
      XCTAssertThrowsError(try MetadataPairingID(bootstrap: Data(bootstrap.utf8)))
    }
  }

  func testExistingRememberedTT14ShapeStillRestoresWithoutAnyPIN() throws {
    let json = """
      {"host":"10.0.0.2","pin":"\(String(repeating: "a", count: 64))","token":"\(String(repeating: "x", count: 43))"}
      """
    let remembered = try JSONDecoder().decode(MetadataPair.self, from: Data(json.utf8))
    XCTAssertEqual(remembered.host, "10.0.0.2")
    XCTAssertEqual(remembered.cacheAuthority, remembered.pin)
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

  func testSRPClientMatchesSamsungVectorAndRejectsWrongPINAndIdentity() throws {
    let identity = try MetadataPairingID(bootstrap: Data(
      "1:192.168.1.22:48332:\(String(repeating: "a", count: 64)):\(String(repeating: "c", count: 43))".utf8
    ))
    let keys = SRPKeyPair(
      public: SRPKey(try XCTUnwrap(Data(base64Encoded: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAA=="))),
      private: SRPKey(Data([37]))
    )
    let response = Data("""
      {"id":"\(String(repeating: "i", count: 43))","salt":"AAECAwQFBgcICQoLDA0ODw==","publicKey":"TiFXsYouON9Lthn1KVzjabMxo8ltjNhcJxXkeAAnD7xNxVlQ179pDJkYvixhag8JT/3g2PhETRRrpsBo/xOnrQTrAZaciHsGx7FKMxMYDA7zlYXtPq080EBd31blak+iY/+c9iV1MiuGYA+/jeA3or1m8nzJ7mTsYvXe6JAcxVjNXAG/PfM8/zAvjbB+pwph/jiWygaQhms5MHfyCflZvmk6QfsoBbsK8s78CzhqCmo1BU8VQyol9BSGJ/+wJW/7DQU4+00+g9B1134oPIVEd6eNZ1xMVcFQ4+Docp4cLUd+Zg8oRni+8h41QFBwAt+FLJ89FhF+Qc2JaRCJVN/k7g=="}
      """.utf8)
    let server = Data("""
      {"proof":"K/oSVHkCyGpyltX8gbia5BSgQ0U23Qgot9Tu0mybtXM=","token":"\(String(repeating: "x", count: 43))"}
      """.utf8)
    let exchange = MetadataPINExchange(identity: identity, keys: keys)
    let proof = try exchange.answer(response, pin: "0042")
    XCTAssertEqual(proof.headers["X-TailTune-Pairing-Proof"], "/9GTyfGpI3rOc0rhD0/9JJuL6ZNgvEtBmBrq8bsuwxE=")
    XCTAssertEqual(try proof.verifiedPair(server, identity: identity).host, identity.host)
    XCTAssertThrowsError(try exchange.answer(response, pin: "0043").verifiedPair(server, identity: identity))
    let impostor = try MetadataPairingID(bootstrap: Data(
      "1:192.168.1.22:48332:\(String(repeating: "b", count: 64)):\(String(repeating: "c", count: 43))".utf8
    ))
    let wrongIdentity = MetadataPINExchange(identity: impostor, keys: keys)
    XCTAssertThrowsError(try wrongIdentity.answer(response, pin: "0042").verifiedPair(server, identity: impostor))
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
