import Dispatch
import Foundation

struct BLEInitialization {
  enum Phase {
    case services, characteristics, subscription, snapshot, ready, stopped
  }

  let id = UUID()
  let deadline: DispatchTime
  private(set) var phase: Phase = .services

  var allowsRequests: Bool { phase == .ready }

  func isWaiting(for phase: Phase, attempt: UUID, now: DispatchTime) -> Bool {
    id == attempt && self.phase == phase && now < deadline
  }

  mutating func advance(from phase: Phase, attempt: UUID, now: DispatchTime) -> Bool {
    guard isWaiting(for: phase, attempt: attempt, now: now) else { return false }
    switch phase {
    case .services: self.phase = .characteristics
    case .characteristics: self.phase = .subscription
    case .subscription: self.phase = .snapshot
    case .snapshot, .ready, .stopped: return false
    }
    return true
  }

  mutating func complete(snapshot: JSONValue, attempt: UUID, now: DispatchTime) throws -> Bool {
    guard isWaiting(for: .snapshot, attempt: attempt, now: now) else { return false }
    _ = try snapshot.decode(Snapshot.self)
    phase = .ready
    return true
  }

  func hasTimedOut(attempt: UUID, now: DispatchTime) -> Bool {
    id == attempt && phase != .ready && phase != .stopped && now >= deadline
  }

  mutating func stop() {
    phase = .stopped
  }
}
