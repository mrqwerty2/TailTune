import Foundation
import XCTest

@testable import TailTuneProtocol

final class SamsungNetworkStatusTests: XCTestCase {
  private func snapshot(_ device: String) throws -> Snapshot {
    let payload = """
      {"device":\(device),"playback":{"isPlaying":false,"positionMs":0,"durationMs":0}}
      """
    return try JSONDecoder().decode(Snapshot.self, from: Data(payload.utf8))
  }

  func testOlderPeerHasUnknownSamsungNetworkEvenWhenNavidromeIsOnline() throws {
    let result = try snapshot(#"{"navidromeOnline":true,"batteryPercent":50}"#)
    XCTAssertEqual(result.device?.navidromeOnline, true)
    XCTAssertNil(result.device?.networkAvailability)
    XCTAssertNil(result.device?.networkWifi)
    XCTAssertNil(result.device?.networkMetered)
  }

  func testExplicitNoNetworkIsDifferentFromMissingInfo() throws {
    let noNetwork = try snapshot(#"{"networkAvailability":"none"}"#)
    let unknown = try snapshot(#"{"networkAvailability":null}"#)
    XCTAssertEqual(noNetwork.device?.networkAvailability, .noNetwork)
    XCTAssertNil(noNetwork.device?.networkWifi)
    XCTAssertNil(noNetwork.device?.networkMetered)
    XCTAssertNil(unknown.device?.networkAvailability)
  }

  func testLocalAndValidatedWifiWithMetering() throws {
    let local = try snapshot(#"{"networkAvailability":"local","networkWifi":true,"networkMetered":false}"#)
    let validated = try snapshot(#"{"networkAvailability":"validated","networkWifi":false,"networkMetered":true}"#)
    XCTAssertEqual(local.device?.networkAvailability, .local)
    XCTAssertEqual(local.device?.networkWifi, true)
    XCTAssertEqual(local.device?.networkMetered, false)
    XCTAssertEqual(validated.device?.networkAvailability, .validated)
    XCTAssertEqual(validated.device?.networkWifi, false)
    XCTAssertEqual(validated.device?.networkMetered, true)
  }

  func testUnknownAndMalformedFieldsDoNotBreakPlaybackDecoding() throws {
    let unknown = try snapshot(#"{"networkAvailability":"future","networkWifi":3,"networkMetered":null}"#)
    XCTAssertFalse(unknown.playback.isPlaying)
    XCTAssertNil(unknown.device?.networkAvailability)
    XCTAssertNil(unknown.device?.networkWifi)
    XCTAssertNil(unknown.device?.networkMetered)
    let vpn = try snapshot(#"{"networkAvailability":"validated","networkMetered":true}"#)
    XCTAssertEqual(vpn.device?.networkAvailability, .validated)
    XCTAssertNil(vpn.device?.networkWifi)
    XCTAssertEqual(vpn.device?.networkMetered, true)
  }
}
