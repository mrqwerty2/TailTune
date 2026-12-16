import Dispatch
import Foundation

final class BLERequestCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  var isCancelled: Bool { lock.withLock { cancelled } }

  func cancel() { lock.withLock { cancelled = true } }
}

struct BLEWriteQueue {
  private struct Frame {
    let requestID: UInt32
    let deadline: DispatchTime
    let data: Data
    let cancellation: BLERequestCancellation?
  }

  private var frames: [Frame] = []
  private(set) var acknowledgementDeadline: DispatchTime?

  mutating func enqueue(
    _ data: [Data], requestID: UInt32, deadline: DispatchTime,
    cancellation: BLERequestCancellation? = nil
  ) {
    frames.append(contentsOf: data.map {
      Frame(requestID: requestID, deadline: deadline, data: $0, cancellation: cancellation)
    })
  }

  mutating func removeUnsentFrames(for requestID: UInt32) {
    frames.removeAll { $0.requestID == requestID }
  }

  mutating func beginWrite(now: DispatchTime) -> Data? {
    guard acknowledgementDeadline == nil else { return nil }
    // An ACK can beat cleanup scheduled by a timeout or task cancellation.
    while let first = frames.first, first.deadline <= now || first.cancellation?.isCancelled == true {
      frames.removeFirst()
    }
    guard !frames.isEmpty else { return nil }

    acknowledgementDeadline = now + 8
    return frames.removeFirst().data
  }

  mutating func acknowledgeWrite() -> Bool {
    guard acknowledgementDeadline != nil else { return false }
    acknowledgementDeadline = nil
    return true
  }
}
