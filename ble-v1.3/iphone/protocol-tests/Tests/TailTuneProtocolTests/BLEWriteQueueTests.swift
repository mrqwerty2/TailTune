import Dispatch
import Foundation
import XCTest

@testable import TailTuneProtocol

final class BLEWriteQueueTests: XCTestCase {
  private let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)

  func testCancelledFramesStayUnsentEvenBeforeMainActorCleanup() {
    var queue = BLEWriteQueue()
    let cancellation = BLERequestCancellation()
    queue.enqueue([Data([1])], requestID: 1, deadline: now + 30)
    XCTAssertEqual(queue.beginWrite(now: now), Data([1]))
    queue.enqueue([Data([2]), Data([3])], requestID: 2, deadline: now + 30,
                  cancellation: cancellation)
    queue.enqueue([Data([4])], requestID: 3, deadline: now + 30)
    cancellation.cancel()

    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertEqual(queue.beginWrite(now: now + 1), Data([4]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertNil(queue.beginWrite(now: now + 1))
  }

  func testUnacknowledgedWriteKeepsOneDeadlineUntilTransportReset() {
    var queue = BLEWriteQueue()
    queue.enqueue([Data([1]), Data([2])], requestID: 1, deadline: now + 30)
    XCTAssertEqual(queue.beginWrite(now: now), Data([1]))
    XCTAssertEqual(queue.acknowledgementDeadline, now + 8)
    XCTAssertNil(queue.beginWrite(now: now + 9))
    XCTAssertEqual(queue.acknowledgementDeadline, now + 8)
    queue = BLEWriteQueue()
    XCTAssertNil(queue.acknowledgementDeadline)
    XCTAssertFalse(queue.acknowledgeWrite())
  }

  func testExpiredQueuedCommandIsRemovedWithoutDisturbingInFlightWrite() {
    var queue = BLEWriteQueue()
    queue.enqueue([Data([1]), Data([2])], requestID: 1, deadline: now + 10)
    XCTAssertEqual(queue.beginWrite(now: now), Data([1]))
    queue.enqueue([Data([3]), Data([4])], requestID: 2, deadline: now + 1)
    queue.enqueue([Data([5])], requestID: 3, deadline: now + 10)

    queue.removeUnsentFrames(for: 2)
    XCTAssertNil(queue.beginWrite(now: now + 1))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertEqual(queue.beginWrite(now: now + 1), Data([2]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertEqual(queue.beginWrite(now: now + 1), Data([5]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertNil(queue.beginWrite(now: now + 1))
  }

  func testWriteAcknowledgedAtDeadlineSkipsExpiredFramesBeforeTimeoutCallback() {
    var queue = BLEWriteQueue()
    queue.enqueue([Data([1]), Data([2])], requestID: 1, deadline: now + 1)
    queue.enqueue([Data([3])], requestID: 2, deadline: now + 1)
    queue.enqueue([Data([4])], requestID: 3, deadline: now + 2)

    XCTAssertEqual(queue.beginWrite(now: now), Data([1]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertEqual(queue.beginWrite(now: now + 1), Data([4]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertNil(queue.beginWrite(now: now + 1))
  }

  func testTimeoutOfPartiallySentCommandKeepsAcknowledgmentSlot() {
    var queue = BLEWriteQueue()
    queue.enqueue([Data([1]), Data([2])], requestID: 1, deadline: now + 1)
    queue.enqueue([Data([3])], requestID: 2, deadline: now + 2)

    XCTAssertEqual(queue.beginWrite(now: now), Data([1]))
    queue.removeUnsentFrames(for: 1)
    XCTAssertNil(queue.beginWrite(now: now + 1))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertEqual(queue.beginWrite(now: now + 1), Data([3]))
    XCTAssertTrue(queue.acknowledgeWrite())
    XCTAssertFalse(queue.acknowledgeWrite())
  }
}
