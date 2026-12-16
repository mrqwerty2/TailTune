import Foundation
import XCTest

@testable import TailTuneProtocol

final class ConnectionDiagnosticsTests: XCTestCase {
  private let now = ContinuousClock.now

  private func report(
    _ history: ConnectionDiagnostics = ConnectionDiagnostics(),
    link: ConnectionDiagnostics.LinkState = .idle,
    remembered: ConnectionDiagnostics.RememberedDevice = .notSaved,
    pending: Int = 0, battery: BatteryReading.Status = .unavailable,
    device: DeviceInfo? = nil, iphoneVersion: String? = nil
  ) -> ConnectionDiagnosticReport {
    ConnectionDiagnosticReport(
      diagnostics: history, link: link, remembered: remembered, pending: pending,
      battery: battery, device: device, iphoneVersion: iphoneVersion, now: now
    )
  }

  private func device(_ json: String) throws -> DeviceInfo {
    try JSONDecoder().decode(DeviceInfo.self, from: Data(json.utf8))
  }

  func testFirstReportHasNoInventedConnectionOrProtocolSuccess() {
    let result = report(link: .reconnecting, remembered: .checking, pending: 1)
    XCTAssertTrue(result.copyText.contains("BLE connection: Reconnecting"))
    XCTAssertTrue(result.copyText.contains("Remembered Samsung: Checking availability"))
    XCTAssertTrue(result.copyText.contains("Last successful connection: None this launch"))
    XCTAssertTrue(result.copyText.contains("Last verified BLE protocol: Unknown"))
    XCTAssertTrue(result.copyText.contains("Pending requests: 1"))
  }

  func testReadyAndRequestSuccessRecordDistinctTimesAndRetryCount() {
    var history = ConnectionDiagnostics()
    history.attemptedReconnect()
    history.attemptedReconnect()
    history.becameReady(version: 1, now: now.advanced(by: .seconds(-120)))
    history.requestSucceeded(now: now.advanced(by: .seconds(-6)))
    let result = report(history, link: .ready, remembered: .ready)
    XCTAssertTrue(result.copyText.contains("Last successful connection: 2m ago"))
    XCTAssertTrue(result.copyText.contains("Last successful request: 6s ago"))
    XCTAssertTrue(result.copyText.contains("Reconnection attempts: 2"))
    XCTAssertTrue(result.copyText.contains("Pending requests: 0"))
    XCTAssertTrue(result.copyText.contains("Last verified BLE protocol: 1"))
  }

  func testHistoryCoalescesAndKeepsNewestEightEntries() throws {
    var history = ConnectionDiagnostics()
    history.record(.bluetoothUnavailable, now: now)
    history.record(.linkLost, now: now)
    history.record(.connectionTimeout, now: now)
    history.record(.serviceDiscovery, now: now)
    history.record(.characteristicDiscovery, now: now)
    history.record(.subscription, now: now)
    history.record(.initialization, now: now)
    history.record(.receiveFailed, now: now)
    history.record(.writeFailed, now: now.advanced(by: .seconds(-3)))
    history.record(.writeFailed, now: now)

    XCTAssertEqual(history.history.count, ConnectionDiagnostics.historyLimit)
    XCTAssertEqual(history.history.first?.failure, .linkLost)
    let last = try XCTUnwrap(history.history.last)
    XCTAssertEqual(last.failure, .writeFailed)
    XCTAssertEqual(last.lastSeen, now)
    XCTAssertEqual(last.occurrences, 2)
    XCTAssertEqual(report(history).recentErrors.first, "BLE write failed (×2) · Just now")
  }

  func testExportUsesOnlyAllowlistedDataFromDevice() throws {
    let samsung = try device(#"""
      {"name":"personal-device-1234","appVersion":"1.5.0 token=secret",
       "ssid":"private_wifi","address":"192.168.10.100","model":"private_model",
       "id":"7350f000-7812-4444-ab12-794480009999","token":"super_secret",
       "networkAvailability":"validated","networkWifi":true,"networkMetered":false,
       "batteryPercent":12,"charging":true}
      """#)
    let battery = try XCTUnwrap(BatteryReading.Values(samsung))
    var history = ConnectionDiagnostics()
    history.record(.requestRejected, now: now)
    let result = report(
      history, battery: .stale(battery), device: samsung, iphoneVersion: "https://private.example"
    )
    for forbidden in ["personal-device-1234", "secret", "private_wifi", "192.168.10.100",
                      "private_model", "7350f000", "private.example"] {
      XCTAssertFalse(result.copyText.contains(forbidden))
    }
    XCTAssertTrue(result.copyText.contains("Samsung app: Unknown"))
    XCTAssertTrue(result.copyText.contains("iPhone app: Unknown"))
    XCTAssertTrue(result.copyText.contains("Last reading · 12%"))
    XCTAssertTrue(result.copyText.contains("Validated internet · Wi-Fi · Unmetered"))
    XCTAssertTrue(result.copyText.contains("Samsung rejected a request"))
  }

  func testVersionsAreCanonicalAndOlderSamsungRemainsUnknown() throws {
    let samsung = try device(#"{"appVersion":"1.4.0"}"#)
    XCTAssertTrue(report(device: samsung, iphoneVersion: "01.05.00").copyText.contains("iPhone app: 1.5.0"))
    XCTAssertTrue(report(device: samsung).copyText.contains("Samsung app: 1.4.0"))
    XCTAssertTrue(report(device: try device("{}")).copyText.contains("Samsung app: Unknown"))
    for raw in [" 1.5.0", "1.5.0\nsecret", "1.5.0-beta", "1.5", "١.٥.٠", "1.5.0000"] {
      XCTAssertTrue(report(iphoneVersion: raw).copyText.contains("iPhone app: Unknown"))
    }
  }
}
