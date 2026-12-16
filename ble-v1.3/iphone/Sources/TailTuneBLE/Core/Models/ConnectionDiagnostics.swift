import Foundation

/// In-memory diagnostics. Entries contain categories and elapsed times only.
struct ConnectionDiagnostics {
  enum LinkState: String {
    case unavailable = "Bluetooth unavailable"
    case idle = "Disconnected"
    case scanning = "Scanning"
    case connecting = "Connecting"
    case discovering = "Discovering services"
    case initializing = "Initializing protocol"
    case disconnecting = "Disconnecting"
    case ready = "Ready"
    case reconnecting = "Reconnecting"
  }

  enum RememberedDevice: String {
    case notSaved = "No saved device"
    case radioUnavailable = "Bluetooth unavailable"
    case notChecked = "Availability unknown"
    case checking = "Checking availability"
    case unavailable = "Unavailable"
    case ready = "Connected"
  }

  enum Failure: String {
    case bluetoothUnavailable = "Bluetooth became unavailable"
    case rememberedDeviceNotFound = "Saved Samsung not found"
    case connectionFailed = "Connection attempt failed"
    case connectionTimeout = "Connection attempt timed out"
    case linkLost = "Connection lost"
    case serviceDiscovery = "BLE service discovery failed"
    case characteristicDiscovery = "BLE characteristic discovery failed"
    case serviceChanged = "BLE service changed"
    case subscription = "BLE subscription failed"
    case initializationTimeout = "Protocol setup timed out"
    case initialization = "Protocol setup failed"
    case requestTimeout = "Request timed out"
    case requestRejected = "Samsung rejected a request"
    case invalidMessage = "Invalid BLE message"
    case unsupportedProtocol = "Unsupported protocol version"
    case receiveFailed = "BLE receive failed"
    case writeFailed = "BLE write failed"
    case writeTimeout = "BLE write acknowledgment timed out"
  }

  struct ErrorEntry: Equatable {
    let failure: Failure
    var lastSeen: ContinuousClock.Instant
    var occurrences = 1
  }

  static let historyLimit = 8
  private(set) var history: [ErrorEntry] = []
  private(set) var lastConnection: ContinuousClock.Instant?
  private(set) var lastRequest: ContinuousClock.Instant?
  private(set) var reconnectAttempts = 0
  private(set) var protocolVersion: Int?

  mutating func becameReady(version: Int, now: ContinuousClock.Instant = .now) {
    protocolVersion = version
    lastConnection = now
    lastRequest = now // The readiness check completed a validated snapshot RPC.
  }

  mutating func requestSucceeded(now: ContinuousClock.Instant = .now) {
    lastRequest = now
  }

  mutating func attemptedReconnect() {
    if reconnectAttempts < Int.max { reconnectAttempts += 1 }
  }

  mutating func record(_ failure: Failure, now: ContinuousClock.Instant = .now) {
    if let last = history.indices.last, history[last].failure == failure {
      history[last].lastSeen = now
      if history[last].occurrences < Int.max { history[last].occurrences += 1 }
    } else {
      if history.count == Self.historyLimit { history.removeFirst() }
      history.append(ErrorEntry(failure: failure, lastSeen: now))
    }
  }
}

struct ConnectionDiagnosticReport {
  struct Row: Identifiable {
    let id: String
    let value: String
  }

  let rows: [Row]
  let recentErrors: [String]

  // Only the explicitly listed values below are allowed into this report.
  init(
    diagnostics: ConnectionDiagnostics, link: ConnectionDiagnostics.LinkState,
    remembered: ConnectionDiagnostics.RememberedDevice, pending: Int,
    battery: BatteryReading.Status, device: DeviceInfo?, iphoneVersion: String?,
    now: ContinuousClock.Instant = .now
  ) {
    rows = [
      Row(id: "BLE connection", value: link.rawValue),
      Row(id: "Remembered Samsung", value: remembered.rawValue),
      Row(id: "Last successful connection", value: Self.age(diagnostics.lastConnection, now: now)),
      Row(id: "Reconnection attempts", value: String(diagnostics.reconnectAttempts)),
      Row(id: "Last successful request", value: Self.age(diagnostics.lastRequest, now: now)),
      Row(id: "Pending requests", value: String(max(0, pending))),
      Row(id: "Last verified BLE protocol", value: diagnostics.protocolVersion.map(String.init) ?? "Unknown"),
      Row(id: "Samsung battery", value: Self.batteryDescription(battery)),
      Row(id: "Samsung network", value: Self.networkDescription(device)),
      Row(id: "iPhone app", value: Self.appVersion(iphoneVersion) ?? "Unknown"),
      Row(id: "Samsung app", value: Self.appVersion(device?.appVersion) ?? "Unknown"),
    ]
    recentErrors = diagnostics.history.reversed().map {
      let count = $0.occurrences > 1 ? " (×\($0.occurrences))" : ""
      return "\($0.failure.rawValue)\(count) · \(Self.age($0.lastSeen, now: now))"
    }
  }

  var copyText: String {
    (["TailTune diagnostics"] + rows.map { "\($0.id): \($0.value)" } +
      ["Recent connection errors"] + (recentErrors.isEmpty ? ["None recorded"] : recentErrors))
      .joined(separator: "\n")
  }

  private static func age(_ instant: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> String {
    guard let instant else { return "None this launch" }
    let seconds = max(0, instant.duration(to: now).components.seconds)
    switch seconds {
    case 0: return "Just now"
    case 1..<60: return "\(seconds)s ago"
    case 60..<3600: return "\(seconds / 60)m ago"
    default: return "\(seconds / 3600)h ago"
    }
  }

  private static func appVersion(_ raw: String?) -> String? {
    guard let raw, raw.utf8.count <= 11 else { return nil }
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var numbers: [Int] = []
    for part in parts {
      guard (1...3).contains(part.utf8.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
        let number = Int(part) else { return nil }
      numbers.append(number)
    }
    return numbers.map(String.init).joined(separator: ".")
  }

  private static func batteryDescription(_ battery: BatteryReading.Status) -> String {
    let values: BatteryReading.Values
    let prefix: String
    switch battery {
    case .unavailable: return "Unavailable"
    case .current(let reading):
      values = reading
      prefix = ""
    case .stale(let reading):
      values = reading
      prefix = "Last reading · "
    }
    let level = values.percent.map { "\($0)%" } ?? "Percentage unavailable"
    let charging: String
    switch values.charging {
    case .charging: charging = "Charging"
    case .full: charging = "Fully charged"
    case .notCharging: charging = "Not charging"
    case nil: charging = "Charging status unavailable"
    }
    return "\(prefix)\(level) · \(charging)"
  }

  private static func networkDescription(_ device: DeviceInfo?) -> String {
    switch device?.networkAvailability {
    case nil: return "Unavailable"
    case .some(.noNetwork): return "No network"
    case .some(let available):
      var parts = [available == .local ? "Local network" : "Validated internet"]
      if let wifi = device?.networkWifi { parts.append(wifi ? "Wi-Fi" : "Other connection") }
      if let metered = device?.networkMetered { parts.append(metered ? "Metered" : "Unmetered") }
      return parts.joined(separator: " · ")
    }
  }
}
