import Dispatch
import Foundation

struct BLEWriteQueue {
  private struct Frame {
    let requestID: UInt32
    let deadline: DispatchTime
    let data: Data
  }

  private var frames: [Frame] = []
  private var writeInFlight = false

  mutating func enqueue(_ data: [Data], requestID: UInt32, deadline: DispatchTime) {
    frames.append(contentsOf: data.map { Frame(requestID: requestID, deadline: deadline, data: $0) })
  }

  mutating func removeUnsentFrames(for requestID: UInt32) {
    frames.removeAll { $0.requestID == requestID }
  }

  mutating func beginWrite(now: DispatchTime) -> Data? {
    guard !writeInFlight else { return nil }
    // A write callback can run before an already-due timeout handler.
    while let first = frames.first, first.deadline <= now {
      frames.removeFirst()
    }
    guard !frames.isEmpty else { return nil }

    writeInFlight = true
    return frames.removeFirst().data
  }

  mutating func acknowledgeWrite() -> Bool {
    guard writeInFlight else { return false }
    writeInFlight = false
    return true
  }
}
