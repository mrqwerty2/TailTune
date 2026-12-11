import Dispatch
import Foundation
import XCTest

@testable import TailTuneProtocol

final class BLEReconnectPolicyTests: XCTestCase {
  private let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
  private let samsung = UUID()

  private func foregroundPolicy() -> BLEReconnectPolicy {
    var policy = BLEReconnectPolicy(peripheralID: samsung)
    policy.setBluetoothAvailable(true)
    policy.setForeground(true)
    return policy
  }

  func testBoundedBackoffAndSinglePendingRetry() throws {
    var policy = foregroundPolicy()
    var clock = now
    for delay in [1, 2, 4, 8, 16, 20] {
      let retry = try XCTUnwrap(policy.schedule(now: clock))
      XCTAssertEqual(retry.peripheralID, samsung)
      XCTAssertEqual(retry.deadline, clock + .seconds(delay))
      XCTAssertNil(policy.schedule(now: clock))
      // Darwin can round a one-nanosecond subtraction to the same clock tick.
      XCTAssertFalse(policy.consume(retry, now: retry.deadline - .milliseconds(1)))
      XCTAssertTrue(policy.consume(retry, now: retry.deadline))
      XCTAssertFalse(policy.consume(retry, now: retry.deadline))
      clock = retry.deadline
    }
    XCTAssertNil(policy.schedule(now: clock))
    policy.remember(samsung)
    XCTAssertEqual(policy.schedule(now: clock)?.deadline, clock + 1)
  }

  func testUserDisconnectCancelsAndForgetsAcrossBluetoothChanges() throws {
    var policy = foregroundPolicy()
    let retry = try XCTUnwrap(policy.schedule(now: now))
    policy.forget()
    XCTAssertFalse(policy.consume(retry, now: retry.deadline))
    policy.setBluetoothAvailable(false)
    policy.setBluetoothAvailable(true)
    XCTAssertNil(policy.schedule(now: retry.deadline, immediate: true))
    XCTAssertNil(policy.peripheralID)
  }

  func testBluetoothUnavailableInvalidatesTimerAndRecoveryGetsFreshTicket() throws {
    var policy = foregroundPolicy()
    let obsolete = try XCTUnwrap(policy.schedule(now: now))
    policy.setBluetoothAvailable(false)
    XCTAssertNil(policy.schedule(now: now))
    policy.setBluetoothAvailable(true)
    let recovery = try XCTUnwrap(policy.schedule(now: now + 2, immediate: true))
    XCTAssertNotEqual(obsolete.id, recovery.id)
    XCTAssertFalse(policy.consume(obsolete, now: recovery.deadline))
    XCTAssertTrue(policy.consume(recovery, now: recovery.deadline))
    XCTAssertEqual(policy.schedule(now: recovery.deadline)?.deadline, recovery.deadline + 2)
  }

  func testBackgroundReplacesTimerWithOneSystemManagedAttempt() throws {
    var policy = foregroundPolicy()
    let obsolete = try XCTUnwrap(policy.schedule(now: now))
    policy.setForeground(false)
    let background = try XCTUnwrap(policy.schedule(now: now))
    XCTAssertEqual(background.deadline, now)
    XCTAssertFalse(policy.consume(obsolete, now: now + 2))
    XCTAssertTrue(policy.consume(background, now: now))
    policy.remember(samsung)
    XCTAssertNil(policy.schedule(now: now + 2))

    policy.setForeground(true)
    XCTAssertEqual(policy.schedule(now: now + 5, immediate: true)?.deadline, now + 5)
  }

  func testObsoleteRetryCannotConsumeReplacementForSamePeripheral() throws {
    var policy = foregroundPolicy()
    let obsolete = try XCTUnwrap(policy.schedule(now: now))
    policy.cancelPending()
    let replacement = try XCTUnwrap(policy.schedule(now: now))
    XCTAssertEqual(obsolete.deadline, replacement.deadline)
    XCTAssertFalse(policy.consume(obsolete, now: replacement.deadline))
    XCTAssertTrue(policy.consume(replacement, now: replacement.deadline))
  }

  func testOnlySuccessfulPeripheralReplacesSavedTarget() throws {
    var policy = foregroundPolicy()
    let old = try XCTUnwrap(policy.schedule(now: now))
    let replacement = UUID()
    policy.remember(replacement)
    XCTAssertFalse(policy.consume(old, now: old.deadline))
    XCTAssertEqual(policy.schedule(now: now, immediate: true)?.peripheralID, replacement)
  }
}
