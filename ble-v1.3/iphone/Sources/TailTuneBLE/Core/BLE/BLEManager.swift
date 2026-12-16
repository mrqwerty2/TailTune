import Combine
import CoreBluetooth
import Foundation

@MainActor
final class BLEManager: NSObject, ObservableObject {
  enum ConnectionState: Equatable {
    case unavailable(String)
    case idle
    case scanning
    case connecting(String)
    case discovering(String)
    case initializing(String)
    case disconnecting
    case ready(String)
    case reconnecting(String)

    var title: String {
      switch self {
      case .unavailable(let text): return text
      case .idle: return "Disconnected"
      case .scanning: return "Scanning…"
      case .connecting(let name): return "Connecting to \(name)…"
      case .discovering(let name): return "Preparing \(name)…"
      case .initializing(let name): return "Checking connection to \(name)…"
      case .disconnecting: return "Disconnecting…"
      case .ready(let name): return "Connected to \(name)"
      case .reconnecting(let name): return "Reconnecting to \(name)…"
      }
    }

    var diagnosticState: ConnectionDiagnostics.LinkState {
      switch self {
      case .unavailable: return .unavailable
      case .idle: return .idle
      case .scanning: return .scanning
      case .connecting: return .connecting
      case .discovering: return .discovering
      case .initializing: return .initializing
      case .disconnecting: return .disconnecting
      case .ready: return .ready
      case .reconnecting: return .reconnecting
      }
    }

    var isReady: Bool {
      if case .ready = self { return true }
      return false
    }
  }

  struct Candidate: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
  }

  enum BLEError: Error, LocalizedError {
    case notReady
    case encodeFailed
    case timeout
    case requestQueueFull
    case disconnected
    case transport(String)
    case protocolError(String)

    var errorDescription: String? {
      switch self {
      case .notReady: return "TailTune is not connected."
      case .encodeFailed: return "Could not encode the BLE request."
      case .timeout: return "The Samsung did not respond in time."
      case .requestQueueFull: return "Too many BLE requests are pending."
      case .disconnected: return "Bluetooth disconnected before the request completed."
      case .transport(let message): return message
      case .protocolError(let message): return message
      }
    }
  }

  @Published private(set) var connectionState: ConnectionState = .idle
  @Published private(set) var candidates: [Candidate] = []
  @Published private(set) var latestFailure: ConnectionDiagnostics.Failure?
  private var diagnostics = ConnectionDiagnostics()
  private var checkedRememberedAvailability = false

  var onReady: (() -> Void)?
  var onEvent: ((TailTuneRPCEvent) -> Void)?

  private var central: CBCentralManager!
  private var peripheralsByID: [UUID: CBPeripheral] = [:]
  private var peripheral: CBPeripheral?
  private var discoveredService: CBService?
  private var initialization: BLEInitialization?
  private var rxCharacteristic: CBCharacteristic?
  private var txCharacteristic: CBCharacteristic?
  private var pairingCharacteristic: CBCharacteristic?
  private struct PairingRead {
    let id: UUID
    let continuation: CheckedContinuation<Data, Error>
    let timeout: DispatchWorkItem
  }
  private var pairingRead: PairingRead?
  @Published private var awaitingPairingCallback = false

  var metadataPairingAvailability: MetadataPairingState.BluetoothAvailability {
    guard connectionState.isReady else { return .disconnected }
    guard pairingCharacteristic != nil else { return .unsupported }
    return awaitingPairingCallback ? .awaitingPreviousRead : .ready
  }
  private let assembler = TailTuneMessageAssembler()

  private static let pendingRequestLimit = 24
  private var nextMessageID: UInt32 = 1
  private struct PendingRequest {
    let continuation: CheckedContinuation<JSONValue, Error>
    let deadline: DispatchTime
    let cancellation: BLERequestCancellation
    let timeout: DispatchWorkItem
  }
  private var pending: [UInt32: PendingRequest] = [:]

  private var writeQueue = BLEWriteQueue()
  private var writeWatchdog: DispatchWorkItem?
  private let rememberedPeripheral: RememberedPeripheral
  private var reconnect: BLEReconnectPolicy
  private var retryWork: DispatchWorkItem?
  private var scanWork: DispatchWorkItem?
  private var scanID: UUID?
  private var scanTarget: UUID?
  private var connectWork: DispatchWorkItem?
  private var connectID: UUID?
  private var intentionalDisconnect = false
  private var didOfferDiscovery = false
  private var restoredScanNeedsStopping = false
  private var unwantedRestoredPeripherals: [CBPeripheral] = []

  override init() {
    let remembered = RememberedPeripheral(defaults: .standard)
    rememberedPeripheral = remembered
    reconnect = BLEReconnectPolicy(peripheralID: remembered.id)
    super.init()
    central = CBCentralManager(
      delegate: self,
      queue: nil,
      options: [CBCentralManagerOptionRestoreIdentifierKey: "dev.tailtune.ios.central"]
    )
  }

  func setForeground(_ active: Bool) {
    guard reconnect.foreground != active else { return }
    cancelRetry()
    reconnect.setForeground(active)

    if active {
      resumeConnectionFlow()
    } else {
      let wasScanning = scanID != nil
      stopScan()
      connectWork?.cancel()
      connectWork = nil
      if wasScanning { connectionState = .idle }
      scheduleReconnect()
    }
  }

  func scan() {
    guard reconnect.foreground, reconnect.bluetoothAvailable, peripheral == nil else { return }
    didOfferDiscovery = true
    cancelRetry()
    startScan(target: nil)
  }

  private func startScan(target: UUID?) {
    stopScan()
    let id = UUID()
    scanID = id
    scanTarget = target
    candidates.removeAll()
    peripheralsByID.removeAll()
    connectionState = target == nil ? .scanning : .reconnecting("Samsung")
    central.scanForPeripherals(
      withServices: [TailTuneBLEUUID.service],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.scanID == id else { return }
      self.stopScan()
      if target != nil {
        self.recordFailure(.rememberedDeviceNotFound)
        self.scheduleReconnect()
      } else {
        self.connectionState = .idle
      }
    }
    scanWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
  }

  private func stopScan() {
    scanWork?.cancel()
    scanWork = nil
    scanID = nil
    scanTarget = nil
    if central.state == .poweredOn, central.isScanning { central.stopScan() }
  }

  func connect(to candidate: Candidate) {
    guard reconnect.foreground, let found = peripheralsByID[candidate.id],
      peripheral == nil, reconnect.bluetoothAvailable else { return }
    intentionalDisconnect = false
    connect(found, name: candidate.name, reconnecting: false)
  }

  var canDisconnect: Bool {
    if case .reconnecting = connectionState { return true }
    return peripheral != nil && connectionState != .disconnecting
  }

  var readySession: (peripheralID: UUID, id: UUID)? {
    guard connectionState.isReady, let peripheral, let initialization,
      initialization.allowsRequests else { return nil }
    return (peripheral.identifier, initialization.id)
  }

  var hasRememberedDevice: Bool { reconnect.peripheralID != nil }
  var canForgetRememberedDevice: Bool { peripheral == nil && hasRememberedDevice }

  private var rememberedAvailability: ConnectionDiagnostics.RememberedDevice {
    guard let saved = reconnect.peripheralID else { return .notSaved }
    guard reconnect.bluetoothAvailable else { return .radioUnavailable }
    if readySession?.peripheralID == saved { return .ready }
    if peripheral?.identifier == saved || scanTarget == saved || reconnect.pending != nil {
      return .checking
    }
    return checkedRememberedAvailability ? .unavailable : .notChecked
  }

  func diagnosticReport(
    battery: BatteryReading.Status, device: DeviceInfo?, iphoneVersion: String?,
    now: ContinuousClock.Instant = .now
  ) -> ConnectionDiagnosticReport {
    ConnectionDiagnosticReport(
      diagnostics: diagnostics, link: connectionState.diagnosticState,
      remembered: rememberedAvailability, pending: pending.count,
      battery: battery, device: device, iphoneVersion: iphoneVersion, now: now
    )
  }

  private func recordFailure(_ failure: ConnectionDiagnostics.Failure) {
    diagnostics.record(failure)
    if latestFailure != failure { latestFailure = failure }
  }

  func disconnect() {
    intentionalDisconnect = true
    cancelRetry()
    stopScan()
    reconnect.forget()
    rememberedPeripheral.forget()
    latestFailure = nil
    checkedRememberedAvailability = false
    guard let peripheral else {
      let state: ConnectionState
      if case .unavailable = connectionState { state = connectionState } else { state = .idle }
      resetConnectionState(to: state, error: BLEError.disconnected)
      return
    }
    if central.state == .poweredOn {
      closeConnection(peripheral)
    } else {
      // A restored attempt may be visible before CoreBluetooth allows cancellation.
      unwantedRestoredPeripherals.append(peripheral)
      resetConnectionState(to: .unavailable("Checking Bluetooth…"), error: BLEError.disconnected)
    }
  }

  func request(op: String, args: [String: JSONValue] = [:], timeout: TimeInterval = 45) async throws
    -> JSONValue
  {
    guard connectionState.isReady, initialization?.allowsRequests == true else {
      throw BLEError.notReady
    }
    return try await sendRequest(op: op, args: args, deadline: .now() + timeout)
  }

  private func sendRequest(op: String, args: [String: JSONValue] = [:], deadline: DispatchTime)
    async throws -> JSONValue
  {
    guard let peripheral, peripheral.state == .connected, let rxCharacteristic else {
      throw BLEError.notReady
    }
    try Task.checkCancellation()
    guard pending.count < Self.pendingRequestLimit else { throw BLEError.requestQueueFull }
    let id = allocateMessageID()
    let request = TailTuneRPCRequest(id: id, op: op, args: args)
    let message: Data
    do { message = try JSONEncoder().encode(request) } catch { throw BLEError.encodeFailed }

    let packetLimit = max(
      TailTuneFrame.headerSize + 1, peripheral.maximumWriteValueLength(for: .withResponse))
    let frames = try TailTuneFrameCodec.encodeMessage(
      message, messageID: id, maxPacketBytes: packetLimit)

    let cancellation = BLERequestCancellation()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let timeout = DispatchWorkItem { [weak self] in self?.expireRequest(id: id) }
        pending[id] = PendingRequest(
          continuation: continuation, deadline: deadline, cancellation: cancellation, timeout: timeout)
        writeQueue.enqueue(frames, requestID: id, deadline: deadline, cancellation: cancellation)
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: timeout)
        pumpWrites(peripheral: peripheral, characteristic: rxCharacteristic)
      }
    } onCancel: {
      cancellation.cancel()
      Task { @MainActor [weak self] in
        self?.removePendingRequest(id: id)?.continuation.resume(throwing: CancellationError())
      }
    }
  }

  private func allocateMessageID() -> UInt32 {
    // Avoid the theoretical wraparound collision with a request that is still pending.
    repeat {
      let current = nextMessageID
      nextMessageID = nextMessageID == 0x7FFF_FFFF ? 1 : nextMessageID + 1
      if pending[current] == nil { return current }
    } while true
  }

  private func removePendingRequest(id: UInt32) -> PendingRequest? {
    guard let item = pending.removeValue(forKey: id) else { return nil }
    item.timeout.cancel()
    writeQueue.removeUnsentFrames(for: id)
    return item
  }

  private func expireRequest(id: UInt32) {
    guard let item = removePendingRequest(id: id) else { return }
    if item.cancellation.isCancelled {
      item.continuation.resume(throwing: CancellationError())
    } else {
      recordFailure(.requestTimeout)
      item.continuation.resume(throwing: BLEError.timeout)
    }
  }

  private func pumpWrites(peripheral: CBPeripheral, characteristic: CBCharacteristic) {
    guard let first = writeQueue.beginWrite(now: .now()),
      let deadline = writeQueue.acknowledgementDeadline else { return }
    let watchdog = DispatchWorkItem { [weak self, weak peripheral, weak characteristic] in
      guard let self, let peripheral, let characteristic,
        self.peripheral === peripheral, self.rxCharacteristic === characteristic,
        self.writeQueue.acknowledgementDeadline == deadline else { return }
      // CoreBluetooth acknowledgments carry no frame ID. Reset the link before sending again.
      self.closeConnection(peripheral, failure: .writeTimeout)
    }
    writeWatchdog = watchdog
    DispatchQueue.main.asyncAfter(deadline: deadline, execute: watchdog)
    peripheral.writeValue(first, for: characteristic, type: .withResponse)
  }

  private func handleIncoming(_ packet: Data) {
    do {
      guard let completed = try assembler.ingest(packet) else { return }
      let probe = try JSONDecoder().decode(TailTuneRPCProbe.self, from: completed.data)
      if let id = probe.id {
        let response = try JSONDecoder().decode(TailTuneRPCResponse.self, from: completed.data)
        guard id == completed.messageID, let request = pending[id] else { return }
        guard DispatchTime.now() < request.deadline else {
          expireRequest(id: id)
          return
        }
        _ = removePendingRequest(id: id)
        if request.cancellation.isCancelled {
          request.continuation.resume(throwing: CancellationError())
          return
        }
        guard response.v == TailTuneRPCRequest.supportedVersion else {
          let failure = ConnectionDiagnostics.Failure.unsupportedProtocol
          if let peripheral, !connectionState.isReady {
            closeConnection(peripheral, failure: failure)
          } else {
            recordFailure(failure)
          }
          request.continuation.resume(throwing: BLEError.transport(failure.rawValue))
          return
        }
        if response.ok {
          if connectionState.isReady { diagnostics.requestSucceeded() }
          request.continuation.resume(returning: response.data ?? .null)
        } else {
          recordFailure(.requestRejected)
          request.continuation.resume(
            throwing: response.error
              ?? TailTuneRPCErrorPayload(
                code: "remote_error", message: "Samsung returned an unknown error."))
        }
      } else if probe.event != nil {
        let event = try JSONDecoder().decode(TailTuneRPCEvent.self, from: completed.data)
        guard initialization?.allowsRequests == true,
          event.v == TailTuneRPCRequest.supportedVersion, completed.messageID & 0x8000_0000 != 0 else { return }
        onEvent?(event)
      }
    } catch {
      recordFailure(.invalidMessage)
    }
  }

  private func connect(_ peripheral: CBPeripheral, name: String, reconnecting: Bool) {
    guard self.peripheral == nil, reconnect.bluetoothAvailable else { return }
    cancelRetry()
    stopScan()
    self.peripheral = peripheral
    peripheral.delegate = self
    connectionState = reconnecting ? .reconnecting(name) : .connecting(name)

    switch peripheral.state {
    case .connected: beginInitialization(peripheral)
    case .disconnecting: connectionState = .disconnecting
    default:
      connectID = UUID()
      armConnectTimeout()
      if peripheral.state != .connecting {
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
      }
    }
  }

  private func armConnectTimeout() {
    connectWork?.cancel()
    guard reconnect.foreground, let id = connectID else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.connectID == id, let current = self.peripheral else { return }
      if current.state == .connected, self.central.state == .poweredOn {
        self.beginInitialization(current)
      } else {
        self.closeConnection(current, failure: .connectionTimeout)
      }
    }
    connectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
  }

  private func cancelConnectTimeout() {
    connectWork?.cancel()
    connectWork = nil
    connectID = nil
  }

  private func beginInitialization(_ peripheral: CBPeripheral) {
    guard initialization == nil, connectionState != .disconnecting else { return }
    cancelConnectTimeout()
    let attempt = BLEInitialization(deadline: .now() + 20)
    initialization = attempt
    connectionState = .discovering(peripheral.name ?? "Samsung")
    peripheral.discoverServices([TailTuneBLEUUID.service])
    DispatchQueue.main.asyncAfter(deadline: attempt.deadline) { [weak self] in
      guard let self, let current = self.peripheral,
        self.initialization?.hasTimedOut(attempt: attempt.id, now: .now()) == true
      else { return }
      self.closeConnection(current, failure: .initializationTimeout)
    }
  }

  private func finishInitialization(attempt: UUID) async {
    guard let setup = initialization,
      setup.isWaiting(for: .snapshot, attempt: attempt, now: .now()) else {
      return
    }
    do {
      // v1.4 Samsung already supports this read-only RPC.
      let snapshot = try await sendRequest(op: "snapshot", deadline: setup.deadline)
      guard let peripheral,
        peripheral.state == .connected,
        try initialization?.complete(snapshot: snapshot, attempt: attempt, now: .now()) == true
      else { return }
      reconnect.remember(peripheral.identifier)
      rememberedPeripheral.save(peripheral.identifier)
      diagnostics.becameReady(version: TailTuneRPCRequest.supportedVersion)
      latestFailure = nil
      checkedRememberedAvailability = false
      connectionState = .ready(peripheral.name ?? "Samsung")
      onReady?()
    } catch {
      guard let peripheral,
        initialization?.isWaiting(for: .snapshot, attempt: attempt, now: .now()) == true
      else { return }
      closeConnection(peripheral, failure: .initialization)
    }
  }

  private func closeConnection(
    _ peripheral: CBPeripheral, failure: ConnectionDiagnostics.Failure? = nil
  ) {
    guard connectionState != .disconnecting else { return }
    cancelConnectTimeout()
    initialization?.stop()
    if let failure, !intentionalDisconnect { recordFailure(failure) }
    connectionState = .disconnecting
    clearTransport(error: failure.map { BLEError.transport($0.rawValue) } ?? .disconnected)
    central.cancelPeripheralConnection(peripheral)
  }

  private func cancelRetry() {
    retryWork?.cancel()
    retryWork = nil
    reconnect.cancelPending()
  }

  private func resumeConnectionFlow() {
    guard reconnect.bluetoothAvailable else { return }
    if let peripheral {
      if peripheral.state == .connected {
        beginInitialization(peripheral)
      } else if connectID != nil, connectWork == nil {
        armConnectTimeout()
      }
      return
    }
    if reconnect.peripheralID != nil {
      scheduleReconnect(immediate: true)
    } else if reconnect.foreground, !didOfferDiscovery, !intentionalDisconnect {
      scan()
    }
  }

  private func scheduleReconnect(immediate: Bool = false, name: String = "Samsung") {
    guard peripheral == nil, scanID == nil, !intentionalDisconnect,
      reconnect.bluetoothAvailable, reconnect.pending == nil else { return }
    let now = DispatchTime.now()
    guard let retry = reconnect.schedule(now: now, immediate: immediate) else {
      connectionState = .idle
      return
    }
    if retry.deadline <= now {
      runRetry(retry)
    } else {
      connectionState = .reconnecting(name)
      let work = DispatchWorkItem { [weak self] in self?.runRetry(retry) }
      retryWork = work
      DispatchQueue.main.asyncAfter(deadline: retry.deadline, execute: work)
    }
  }

  private func runRetry(_ retry: BLEReconnectPolicy.Retry) {
    guard peripheral == nil, scanID == nil, central.state == .poweredOn,
      reconnect.consume(retry, now: .now()) else { return }
    retryWork = nil
    diagnostics.attemptedReconnect()
    checkedRememberedAvailability = true
    let saved = central.retrievePeripherals(withIdentifiers: [retry.peripheralID])
      .first { reconnect.matchesRemembered($0.identifier) }
    if let saved {
      connect(saved, name: saved.name ?? "Samsung", reconnecting: true)
    } else if let target = reconnect.foregroundDiscoveryTarget {
      // An advertised TailTune service alone is insufficient to select a device.
      startScan(target: target)
    } else {
      recordFailure(.rememberedDeviceNotFound)
      connectionState = .idle
    }
  }

  private func resetConnectionState(to state: ConnectionState, error: BLEError) {
    cancelConnectTimeout()
    peripheral?.delegate = nil
    peripheral = nil
    initialization = nil
    clearTransport(error: error)
    connectionState = state
  }

  func readMetadataPairingBootstrap() async throws -> Data {
    try Task.checkCancellation()
    guard connectionState.isReady, let peripheral else { throw MetadataError.pairingBLERequired }
    guard let characteristic = pairingCharacteristic else { throw MetadataError.pairingBLEUnsupported }
    guard !awaitingPairingCallback else { throw MetadataError.pairingBLEAuthentication }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
        let timeout = DispatchWorkItem { [weak self] in
          self?.finishPairingRead(id, result: .failure(MetadataError.pairingBLEAuthentication))
        }
        pairingRead = PairingRead(id: id, continuation: continuation, timeout: timeout)
        awaitingPairingCallback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: timeout)
        peripheral.readValue(for: characteristic)
      }
    } onCancel: { [weak self] in
      Task { @MainActor in self?.finishPairingRead(id, result: .failure(CancellationError())) }
    }
  }

  private func finishPairingRead(_ id: UUID, result: Result<Data, Error>) {
    guard let request = pairingRead, request.id == id else { return }
    pairingRead = nil
    request.timeout.cancel()
    request.continuation.resume(with: result)
  }

  private func clearTransport(error: BLEError) {
    discoveredService = nil
    rxCharacteristic = nil
    txCharacteristic = nil
    pairingCharacteristic = nil
    awaitingPairingCallback = false
    if let request = pairingRead {
      finishPairingRead(request.id, result: .failure(MetadataError.pairingBLERequired))
    }
    assembler.reset()
    writeWatchdog?.cancel()
    writeWatchdog = nil
    writeQueue = BLEWriteQueue()
    failPending(with: error)
  }

  private func failPending(with error: Error) {
    let requests = pending.values
    pending.removeAll()
    for request in requests {
      request.timeout.cancel()
      request.continuation.resume(throwing: request.cancellation.isCancelled ? CancellationError() : error)
    }
  }
}

extension BLEManager: @preconcurrency CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOn {
      cleanUpRestoredOperations()
      guard !reconnect.bluetoothAvailable else { return }
      reconnect.setBluetoothAvailable(true)
      if peripheral == nil { connectionState = .idle }
      resumeConnectionFlow()
      return
    }

    let reason: String
    switch central.state {
    case .poweredOff: reason = "Bluetooth is off"
    case .unauthorized: reason = "Bluetooth permission is denied"
    case .unsupported: reason = "Bluetooth LE is unavailable"
    case .resetting: reason = "Bluetooth is restarting"
    case .unknown, .poweredOn: reason = "Checking Bluetooth…"
    @unknown default: reason = "Bluetooth is unavailable"
    }
    // Restoration is delivered before the first powered-on update.
    if central.state == .unknown, peripheral != nil, !reconnect.bluetoothAvailable { return }
    if reconnect.bluetoothAvailable, peripheral != nil || reconnect.pending != nil || scanTarget != nil {
      recordFailure(.bluetoothUnavailable)
    }
    reconnect.setBluetoothAvailable(false)
    checkedRememberedAvailability = false
    cancelRetry()
    stopScan()
    candidates.removeAll()
    peripheralsByID.removeAll()
    resetConnectionState(to: .unavailable(reason), error: BLEError.disconnected)
  }

  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi: NSNumber
  ) {
    guard scanID != nil, central.isScanning, self.peripheral == nil else { return }
    let id = peripheral.identifier
    peripheralsByID[id] = peripheral
    let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
    let name = advertised ?? peripheral.name ?? "TailTune Samsung"
    let candidate = Candidate(id: id, name: name, rssi: rssi.intValue)
    if let index = candidates.firstIndex(where: { $0.id == id }) {
      candidates[index] = candidate
    } else {
      candidates.append(candidate)
    }
    candidates.sort { $0.rssi > $1.rssi }
    if id == scanTarget, reconnect.matchesRemembered(id) {
      connect(peripheral, name: name, reconnecting: true)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard peripheral === self.peripheral, peripheral.state == .connected,
      central.state == .poweredOn else { return }
    if connectionState == .disconnecting {
      central.cancelPeripheralConnection(peripheral)
      return
    }
    beginInitialization(peripheral)
  }

  func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
  ) {
    endConnection(peripheral, failure: .connectionFailed)
  }

  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    endConnection(peripheral, failure: .linkLost)
  }

  private func endConnection(_ peripheral: CBPeripheral, failure: ConnectionDiagnostics.Failure) {
    guard peripheral === self.peripheral, peripheral.state == .disconnected else { return }
    if connectionState != .disconnecting, !intentionalDisconnect { recordFailure(failure) }
    resetConnectionState(to: .idle, error: BLEError.disconnected)
    if central.state == .poweredOn, reconnect.matchesRemembered(peripheral.identifier) {
      scheduleReconnect(name: peripheral.name ?? "Samsung")
    }
  }

  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    restoredScanNeedsStopping = central.isScanning ||
      dict[CBCentralManagerRestoredStateScanServicesKey] != nil
    for item in restored {
      guard reconnect.matchesRemembered(item.identifier), !intentionalDisconnect else {
        unwantedRestoredPeripherals.append(item)
        continue
      }
      guard peripheral == nil, item.state != .disconnected else { continue }
      peripheral = item
      item.delegate = self
      if item.state == .disconnecting {
        connectionState = .disconnecting
      } else {
        connectionState = .reconnecting(item.name ?? "Samsung")
        if item.state == .connecting { connectID = UUID() }
      }
    }
    if central.state == .poweredOn { cleanUpRestoredOperations() }
  }

  private func cleanUpRestoredOperations() {
    if restoredScanNeedsStopping { stopScan() }
    restoredScanNeedsStopping = false
    for item in unwantedRestoredPeripherals where item.state != .disconnected {
      central.cancelPeripheralConnection(item)
    }
    unwantedRestoredPeripherals.removeAll()
  }
}

extension BLEManager: @preconcurrency CBPeripheralDelegate {
  private func waitingAttempt(
    for phase: BLEInitialization.Phase, peripheral: CBPeripheral
  ) -> UUID? {
    guard peripheral === self.peripheral, peripheral.state == .connected,
      let initialization,
      initialization.isWaiting(for: phase, attempt: initialization.id, now: .now())
    else { return nil }
    return initialization.id
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let attempt = waitingAttempt(for: .services, peripheral: peripheral) else { return }
    guard error == nil,
      let service = peripheral.services?.first(where: { $0.uuid == TailTuneBLEUUID.service })
    else {
      closeConnection(peripheral, failure: .serviceDiscovery)
      return
    }
    guard initialization?.advance(from: .services, attempt: attempt, now: .now()) == true else {
      return
    }
    discoveredService = service
    // The pairing characteristic is optional on older Samsung builds.
    peripheral.discoverCharacteristics(nil, for: service)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    guard service === discoveredService,
      let attempt = waitingAttempt(for: .characteristics, peripheral: peripheral) else { return }
    guard error == nil,
      let rx = service.characteristics?.first(where: { $0.uuid == TailTuneBLEUUID.rx }),
      rx.properties.contains(.write),
      let tx = service.characteristics?.first(where: { $0.uuid == TailTuneBLEUUID.tx }),
      tx.properties.contains(.indicate) || tx.properties.contains(.notify)
    else {
      closeConnection(peripheral, failure: .characteristicDiscovery)
      return
    }
    guard initialization?.advance(from: .characteristics, attempt: attempt, now: .now()) == true
    else { return }
    rxCharacteristic = rx
    txCharacteristic = tx
    pairingCharacteristic = service.characteristics?.first {
      $0.uuid == TailTuneBLEUUID.metadataPairing && $0.properties.contains(.read)
    }
    if tx.isNotifying {
      beginProtocolInitialization(peripheral)
    } else {
      peripheral.setNotifyValue(true, for: tx)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
    guard peripheral === self.peripheral, let discoveredService,
      invalidatedServices.contains(where: { $0 === discoveredService }) else { return }
    closeConnection(peripheral, failure: .serviceChanged)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard peripheral === self.peripheral, peripheral.state == .connected,
      characteristic === txCharacteristic else { return }
    guard error == nil, characteristic.isNotifying else {
      closeConnection(peripheral, failure: .subscription)
      return
    }
    beginProtocolInitialization(peripheral)
  }

  private func beginProtocolInitialization(_ peripheral: CBPeripheral) {
    guard let attempt = waitingAttempt(for: .subscription, peripheral: peripheral),
      initialization?.advance(from: .subscription, attempt: attempt, now: .now()) == true
    else { return }
    connectionState = .initializing(peripheral.name ?? "Samsung")
    Task { [weak self] in await self?.finishInitialization(attempt: attempt) }
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard peripheral === self.peripheral, peripheral.state == .connected else { return }
    if characteristic === pairingCharacteristic, awaitingPairingCallback {
      awaitingPairingCallback = false
      if let request = pairingRead {
        if error == nil, let data = characteristic.value {
          finishPairingRead(request.id, result: .success(data))
        } else {
          finishPairingRead(request.id, result: .failure(MetadataError.pairingBLEAuthentication))
        }
      }
      return
    }
    guard characteristic === txCharacteristic else { return }
    if error != nil {
      recordFailure(.receiveFailed)
      return
    }
    if let data = characteristic.value { handleIncoming(data) }
  }

  func peripheral(
    _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard peripheral === self.peripheral, peripheral.state == .connected,
      characteristic === rxCharacteristic, writeQueue.acknowledgeWrite() else { return }
    writeWatchdog?.cancel()
    writeWatchdog = nil
    if error != nil {
      closeConnection(peripheral, failure: .writeFailed)
      return
    }
    pumpWrites(peripheral: peripheral, characteristic: characteristic)
  }
}
