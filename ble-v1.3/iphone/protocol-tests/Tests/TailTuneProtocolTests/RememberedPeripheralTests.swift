import Dispatch
import Foundation
import XCTest

@testable import TailTuneProtocol

final class RememberedPeripheralTests: XCTestCase {
  private let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)

  private func withDefaults(_ test: (String, UserDefaults) throws -> Void) throws {
    let suite = "TailTune.RememberedPeripheralTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try test(suite, defaults)
  }

  func testSavedCoreBluetoothIDSurvivesReopeningAndResumesReconnect() throws {
    try withDefaults { suite, defaults in
      let samsung = UUID()
      RememberedPeripheral(defaults: defaults).save(samsung)
      let reopened = RememberedPeripheral(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
      XCTAssertEqual(reopened.id, samsung)

      var policy = BLEReconnectPolicy(peripheralID: reopened.id)
      policy.setBluetoothAvailable(true)
      policy.setForeground(true)
      let retry = try XCTUnwrap(policy.schedule(now: now, immediate: true))
      XCTAssertEqual(retry.peripheralID, samsung)
      XCTAssertTrue(policy.consume(retry, now: now))
      XCTAssertTrue(policy.matchesRemembered(samsung))
      XCTAssertFalse(policy.matchesRemembered(UUID()))
    }
  }

  func testUnavailableSavedDeviceLimitsFallbackToExactUUIDInForeground() throws {
    try withDefaults { _, defaults in
      let samsung = UUID(), nearby = UUID()
      let stored = RememberedPeripheral(defaults: defaults)
      stored.save(samsung)
      var policy = BLEReconnectPolicy(peripheralID: stored.id)
      policy.setBluetoothAvailable(true)
      XCTAssertNil(policy.foregroundDiscoveryTarget)

      policy.setForeground(true)
      XCTAssertEqual(policy.foregroundDiscoveryTarget, samsung)
      XCTAssertFalse(policy.matchesRemembered(nearby))
      XCTAssertEqual(stored.id, samsung)
      policy.setBluetoothAvailable(false)
      XCTAssertNil(policy.foregroundDiscoveryTarget)
    }
  }

  func testReadsCoreBluetoothUUIDFromLegacyDefaultsKey() throws {
    try withDefaults { _, defaults in
      let samsung = UUID()
      defaults.set(samsung.uuidString.lowercased(), forKey: "TailTuneBLE.savedPeripheralID")
      XCTAssertEqual(RememberedPeripheral(defaults: defaults).id, samsung)
    }
  }

  func testMissingOrMalformedLegacyValueDoesNotCreateAutomaticTarget() throws {
    try withDefaults { _, defaults in
      let stored = RememberedPeripheral(defaults: defaults)
      XCTAssertNil(stored.id)
      defaults.set("invalid-id", forKey: "TailTuneBLE.savedPeripheralID")
      XCTAssertNil(stored.id)
      var policy = BLEReconnectPolicy(peripheralID: stored.id)
      policy.setBluetoothAvailable(true)
      policy.setForeground(true)
      XCTAssertNil(policy.schedule(now: now))
      XCTAssertNil(policy.foregroundDiscoveryTarget)
      XCTAssertFalse(policy.matchesRemembered(UUID()))
    }
  }

  func testChangingOrForgettingDevicePersistsAcrossLaunches() throws {
    try withDefaults { suite, defaults in
      let original = UUID(), replacement = UUID()
      let stored = RememberedPeripheral(defaults: defaults)
      stored.save(original)
      stored.save(replacement)
      let reopened = RememberedPeripheral(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
      var policy = BLEReconnectPolicy(peripheralID: reopened.id)
      XCTAssertFalse(policy.matchesRemembered(original))
      XCTAssertTrue(policy.matchesRemembered(replacement))

      policy.setBluetoothAvailable(true)
      let retry = try XCTUnwrap(policy.schedule(now: now))
      policy.forget()
      reopened.forget()
      XCTAssertFalse(policy.consume(retry, now: now))
      let afterDisconnect = RememberedPeripheral(
        defaults: try XCTUnwrap(UserDefaults(suiteName: suite))
      )
      XCTAssertNil(afterDisconnect.id)
      XCTAssertFalse(BLEReconnectPolicy(peripheralID: afterDisconnect.id)
        .matchesRemembered(replacement))
    }
  }
}
