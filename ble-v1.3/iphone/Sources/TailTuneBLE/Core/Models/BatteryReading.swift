import Foundation

struct BatteryReading: Equatable {
  struct Values: Equatable {
    enum Charging: String {
      case charging, full
      case notCharging = "not_charging"
    }

    let percent: Int?
    let charging: Charging?

    init?(_ device: DeviceInfo?) {
      percent = device?.batteryPercent.flatMap { (0...100).contains($0) ? $0 : nil }
      charging = device?.batteryStatus.flatMap(Charging.init(rawValue:)) ??
        device?.charging.map { $0 ? .charging : .notCharging }
      if percent == nil && charging == nil { return nil }
    }

    var isLow: Bool { percent.map { $0 < 15 } ?? false }
  }

  enum Status: Equatable {
    case unavailable
    case current(Values)
    case stale(Values)
  }

  let values: Values
  let peripheralID: UUID
  let sessionID: UUID
  let receivedAt: ContinuousClock.Instant

  func status(
    connectedPeripheralID: UUID?, connectedSessionID: UUID?, now: ContinuousClock.Instant
  ) -> Status {
    if let connectedPeripheralID, connectedPeripheralID != peripheralID { return .unavailable }
    if connectedSessionID != sessionID || now >= receivedAt.advanced(by: .seconds(90)) {
      return .stale(values)
    }
    return .current(values)
  }
}
