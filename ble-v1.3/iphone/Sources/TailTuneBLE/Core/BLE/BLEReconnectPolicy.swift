import Dispatch
import Foundation

struct BLEReconnectPolicy {
  struct Retry: Equatable {
    let id = UUID()
    let peripheralID: UUID
    let deadline: DispatchTime
  }

  private static let delays = [1, 2, 4, 8, 16, 20]

  private(set) var peripheralID: UUID?
  private(set) var bluetoothAvailable = false
  private(set) var foreground = false
  private(set) var pending: Retry?
  private var attempts = 0
  private var usedBackgroundAttempt = false

  init(peripheralID: UUID?) {
    self.peripheralID = peripheralID
  }

  func matchesRemembered(_ id: UUID) -> Bool {
    peripheralID == id
  }

  var foregroundDiscoveryTarget: UUID? {
    foreground && bluetoothAvailable ? peripheralID : nil
  }

  mutating func remember(_ id: UUID) {
    peripheralID = id
    attempts = 0
    cancelPending()
  }

  mutating func forget() {
    peripheralID = nil
    attempts = 0
    cancelPending()
  }

  mutating func setBluetoothAvailable(_ available: Bool) {
    guard bluetoothAvailable != available else { return }
    bluetoothAvailable = available
    attempts = 0
    usedBackgroundAttempt = false
    cancelPending()
  }

  mutating func setForeground(_ active: Bool) {
    guard active != foreground else { return }
    foreground = active
    attempts = 0
    usedBackgroundAttempt = false
    cancelPending()
  }

  mutating func cancelPending() {
    pending = nil
  }

  mutating func schedule(now: DispatchTime, immediate: Bool = false) -> Retry? {
    guard bluetoothAvailable, let peripheralID, pending == nil else { return nil }
    let delay: Int
    if foreground {
      guard attempts < Self.delays.count else { return nil }
      delay = immediate ? 0 : Self.delays[attempts]
    } else {
      guard !usedBackgroundAttempt else { return nil }
      // Register one OS-managed connection in the background. Avoid scans and retry timers.
      delay = 0
    }
    let retry = Retry(peripheralID: peripheralID, deadline: now + .seconds(delay))
    pending = retry
    return retry
  }

  mutating func consume(_ retry: Retry, now: DispatchTime) -> Bool {
    guard pending == retry, now >= retry.deadline else { return false }
    pending = nil
    if foreground {
      attempts += 1
    } else {
      usedBackgroundAttempt = true
    }
    return true
  }
}
