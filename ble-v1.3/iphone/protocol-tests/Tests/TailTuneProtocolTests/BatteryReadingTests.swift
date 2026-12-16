import Foundation
import XCTest

@testable import TailTuneProtocol

final class BatteryReadingTests: XCTestCase {
  private func snapshot(_ device: String) throws -> Snapshot {
    let json = """
      {"device":\(device),"playback":{"isPlaying":false,"positionMs":0,"durationMs":0}}
      """
    return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
  }

  func testDetailedChargingAndFullOverrideLegacyBoolean() throws {
    let full = try snapshot(#"{"batteryPercent":100,"charging":true,"batteryStatus":"full"}"#)
    let charging = try snapshot(#"{"batteryPercent":40,"charging":false,"batteryStatus":"charging"}"#)
    let unplugged = try snapshot(#"{"batteryPercent":40,"charging":true,"batteryStatus":"not_charging"}"#)
    XCTAssertEqual(BatteryReading.Values(full.device)?.charging, .full)
    XCTAssertEqual(BatteryReading.Values(charging.device)?.charging, .charging)
    XCTAssertEqual(BatteryReading.Values(unplugged.device)?.charging, .notCharging)
  }

  func testLegacyResponseAndUnknownFutureStatusUseLegacyCharging() throws {
    let old = try snapshot(#"{"batteryPercent":80,"charging":true}"#)
    let future = try snapshot(#"{"batteryPercent":80,"charging":false,"batteryStatus":"unknown_future"}"#)
    XCTAssertEqual(BatteryReading.Values(old.device)?.charging, .charging)
    XCTAssertEqual(BatteryReading.Values(future.device)?.charging, .notCharging)
  }

  func testChargingAndPercentageCanBeIndependentlyUnavailable() throws {
    let chargingOnly = try snapshot(#"{"batteryPercent":null,"batteryStatus":"charging"}"#)
    let percentOnly = try snapshot(#"{"batteryPercent":38,"charging":null}"#)
    XCTAssertNil(BatteryReading.Values(chargingOnly.device)?.percent)
    XCTAssertEqual(BatteryReading.Values(chargingOnly.device)?.charging, .charging)
    XCTAssertNil(BatteryReading.Values(percentOnly.device)?.charging)
    XCTAssertEqual(BatteryReading.Values(percentOnly.device)?.percent, 38)
  }

  func testMissingOrMalformedBatteryFieldsDoNotBreakSnapshots() throws {
    for payload in ["null", "{}", #"{"batteryPercent":101}"#, #"{"batteryPercent":-1}"#,
                    #"{"batteryPercent":"?", "charging":17, "batteryStatus":false}"#] {
      let response = try snapshot(payload)
      XCTAssertNil(BatteryReading.Values(response.device))
      XCTAssertFalse(response.playback.isPlaying)
    }
  }

  func testLowBatteryThresholdIncludesZeroAndStopsAtFifteen() throws {
    for (percent, isLow) in [(0, true), (14, true), (15, false), (100, false)] {
      let response = try snapshot(#"{"batteryPercent":\#(percent)}"#)
      let values = try XCTUnwrap(BatteryReading.Values(response.device))
      XCTAssertEqual(values.percent, percent)
      XCTAssertEqual(values.isLow, isLow)
    }
  }

  func testReadingBecomesStaleOnTimeoutOrReconnect() throws {
    let response = try snapshot(#"{"batteryPercent":50}"#)
    let values = try XCTUnwrap(BatteryReading.Values(response.device))
    let id = UUID(), session = UUID(), changed = UUID()
    let now = ContinuousClock.now
    let reading = BatteryReading(values: values, peripheralID: id, sessionID: session, receivedAt: now)

    XCTAssertEqual(reading.status(connectedPeripheralID: id, connectedSessionID: session,
                                  now: now.advanced(by: .seconds(89))), .current(values))
    XCTAssertEqual(reading.status(connectedPeripheralID: id, connectedSessionID: session,
                                  now: now.advanced(by: .seconds(90))), .stale(values))
    XCTAssertEqual(reading.status(connectedPeripheralID: nil, connectedSessionID: nil,
                                  now: now), .stale(values))
    XCTAssertEqual(reading.status(connectedPeripheralID: id, connectedSessionID: changed,
                                  now: now), .stale(values))
    XCTAssertEqual(reading.status(connectedPeripheralID: changed, connectedSessionID: changed,
                                  now: now), .unavailable)
  }
}
