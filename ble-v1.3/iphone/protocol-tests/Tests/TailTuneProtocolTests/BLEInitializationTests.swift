import Dispatch
import XCTest

@testable import TailTuneProtocol

final class BLEInitializationTests: XCTestCase {
  private let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
  private let snapshot: JSONValue = .object([
    "playback": .object(["isPlaying": .bool(false), "positionMs": .int(0), "durationMs": .int(0)])
  ])

  func testReadyOnlyAfterDiscoverySubscriptionAndValidSnapshot() throws {
    var setup = BLEInitialization(deadline: now + 20)
    let id = setup.id
    for phase: BLEInitialization.Phase in [.services, .characteristics, .subscription] {
      XCTAssertFalse(setup.allowsRequests)
      XCTAssertTrue(setup.advance(from: phase, attempt: id, now: now))
    }
    XCTAssertFalse(setup.allowsRequests)
    XCTAssertThrowsError(try setup.complete(snapshot: .null, attempt: id, now: now))
    XCTAssertFalse(setup.allowsRequests)
    XCTAssertTrue(try setup.complete(snapshot: snapshot, attempt: id, now: now))
    XCTAssertTrue(setup.allowsRequests)
    XCTAssertFalse(setup.hasTimedOut(attempt: id, now: now + 20))
  }

  func testDelayedServiceDiscoveryCannotSkipToSubscription() throws {
    var setup = BLEInitialization(deadline: now + 20)
    let id = setup.id
    XCTAssertFalse(setup.advance(from: .characteristics, attempt: id, now: now + 10))
    XCTAssertFalse(try setup.complete(snapshot: snapshot, attempt: id, now: now + 10))
    XCTAssertTrue(setup.advance(from: .services, attempt: id, now: now + 19))
    XCTAssertFalse(setup.allowsRequests)
  }

  func testCharacteristicFailureStopsSetupAndRejectsLaterCallbacks() {
    var setup = BLEInitialization(deadline: now + 20)
    let id = setup.id
    XCTAssertTrue(setup.advance(from: .services, attempt: id, now: now))
    setup.stop()
    XCTAssertFalse(setup.advance(from: .characteristics, attempt: id, now: now))
    XCTAssertFalse(setup.allowsRequests)
  }

  func testSnapshotCompletionAtDeadlineCannotMakeConnectionReady() throws {
    var setup = BLEInitialization(deadline: now + 20)
    let id = setup.id
    for phase: BLEInitialization.Phase in [.services, .characteristics, .subscription] {
      XCTAssertTrue(setup.advance(from: phase, attempt: id, now: now))
    }
    XCTAssertFalse(try setup.complete(snapshot: snapshot, attempt: id, now: now + 20))
    XCTAssertTrue(setup.hasTimedOut(attempt: id, now: now + 20))
    XCTAssertFalse(setup.allowsRequests)
  }

  func testDisconnectedAttemptCannotCompleteOrInterfereAfterReconnect() throws {
    var first = BLEInitialization(deadline: now + 20)
    let oldID = first.id
    for phase: BLEInitialization.Phase in [.services, .characteristics, .subscription] {
      XCTAssertTrue(first.advance(from: phase, attempt: oldID, now: now))
    }
    first.stop()
    XCTAssertFalse(try first.complete(snapshot: snapshot, attempt: oldID, now: now))
    XCTAssertFalse(first.allowsRequests)

    var next = BLEInitialization(deadline: now + 25)
    let newID = next.id
    XCTAssertFalse(next.advance(from: .services, attempt: oldID, now: now + 5))
    for phase: BLEInitialization.Phase in [.services, .characteristics, .subscription] {
      XCTAssertTrue(next.advance(from: phase, attempt: newID, now: now + 5))
    }
    XCTAssertFalse(next.hasTimedOut(attempt: oldID, now: now + 20))
    XCTAssertFalse(try next.complete(snapshot: snapshot, attempt: oldID, now: now + 20))
    XCTAssertTrue(try next.complete(snapshot: snapshot, attempt: newID, now: now + 20))
  }
}
