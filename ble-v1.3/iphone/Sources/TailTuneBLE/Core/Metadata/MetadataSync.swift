import Combine
import Foundation
import ImageIO
import Network

@MainActor
final class MetadataSync: ObservableObject {
  @Published private(set) var automatic = UserDefaults.standard.object(forKey: "automaticWiFiMetadata") as? Bool ?? true
  @Published private(set) var snapshot: MetadataSnapshot?
  @Published private(set) var paired = false
  @Published private(set) var pairingState = MetadataPairingState()
  @Published private(set) var reachability: MetadataReachability = .pairingRequired
  @Published private(set) var hasWiFi = false
  @Published private(set) var progress: String?
  @Published private(set) var notice: String?
  @Published private(set) var artworkCount = 0
  @Published private(set) var cacheBytes = 0
  @Published private(set) var artworkRevision = 0
  @Published private(set) var lastReachabilityError: String?
  @Published private(set) var lastPairingError: String?
  @Published private(set) var authenticationStatus = "Unchecked"
  @Published private(set) var serverStatus = "Unknown"
  @Published private(set) var discoveryStatus = "Waiting for a BLE snapshot"
  @Published private(set) var diagnosticAddress: String?

  private let disk: MetadataDisk
  private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
  private var pair = MetadataKeychain.load()
  private var endpoint = MetadataEndpointHint()
  private var foreground = false
  private var task: Task<Void, Never>?
  private var libraryRefresh: Task<Void, Never>?
  private var refreshAfterCurrent = false
  private var isPairing: Bool { pairingState.isPairing }
  private var pendingPairing: (() async throws -> MetadataPair)?
  private var retryAfterCancel = false
  private var retry: Task<Void, Never>?
  private var retryCount = 0
  private var connection: MetadataConnection?
  private var missingArtwork: [String: Date] = [:]

  init() {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    disk = MetadataDisk(root: base.appendingPathComponent("TailTune/metadata-v1", isDirectory: true))
    paired = pair != nil
    if paired {
      reachability = .noWiFi
      authenticationStatus = "Saved credential, unchecked"
      updateDiagnosticEndpoint()
    }
    monitor.pathUpdateHandler = { [weak self] path in
      let available = path.status == .satisfied
      Task { @MainActor in self?.wifiChanged(available) }
    }
    monitor.start(queue: DispatchQueue(label: "TailTune metadata Wi-Fi"))
    Task {
      let restored = try? await disk.restore()
      if snapshot == nil { snapshot = restored }
      await updateStats()
    }
  }

  deinit { monitor.cancel() }

  func setForeground(_ active: Bool) {
    foreground = active
    if active { recheck() }
    else {
      libraryRefresh?.cancel()
      retry?.cancel()
      refreshAfterCurrent = false
      retryAfterCancel = false
      if pendingPairing != nil {
        pendingPairing = nil
        pairingState.finish()
      }
      cancelSync()
    }
  }

  func setAutomatic(_ enabled: Bool) {
    automatic = enabled
    UserDefaults.standard.set(enabled, forKey: "automaticWiFiMetadata")
    if enabled { recheck() }
  }

  private func wifiChanged(_ available: Bool) {
    hasWiFi = available
    guard paired, !isPairing else { return }
    if available { recheck() }
    else {
      retry?.cancel()
      refreshAfterCurrent = false
      reachability = .noWiFi
      notice = nil
      cancelSync()
    }
  }

  func updateBLEEndpoint(_ device: DeviceInfo?, session: UUID) {
    let previous = endpoint.host
    guard endpoint.update(
      session: session, host: device?.metadataHost, port: device?.metadataPort,
      status: device?.metadataServerStatus
    ) else { return }
    updateDiagnosticEndpoint()
    recheck()
    if previous != endpoint.host && refreshAfterCurrent && paired && !isPairing { cancelSync() }
  }

  func libraryChanged() {
    guard automatic, foreground else { return }
    libraryRefresh?.cancel()
    libraryRefresh = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      self?.recheck()
    }
  }

  private func recheck() {
    guard foreground, hasWiFi, pair != nil, !isPairing else { return }
    retry?.cancel()
    retryCount = 0
    if task != nil { refreshAfterCurrent = true }
    else { startSync(manual: false) }
  }

  func retryConnection() {
    guard pair != nil else {
      notice = "Pair Samsung for Wi-Fi first using its PIN."
      return
    }
    guard !isPairing else {
      notice = "Pairing is in progress. Wait for its result before retrying."
      return
    }
    retry?.cancel()
    retryCount = 0
    if task != nil {
      retryAfterCancel = true
      notice = "Restarting the connection check…"
      cancelSync()
    } else {
      startSync(manual: false)
    }
  }

  private func updateDiagnosticEndpoint() {
    switch endpoint.serverStatus {
    case "listening": serverStatus = "Listening (reported over BLE)"
    case "disabled": serverStatus = "Disabled (reported over BLE)"
    case "noAddress": serverStatus = "No local address (reported over BLE)"
    case "listenFailed": serverStatus = "Listener failed (reported over BLE)"
    case "starting": serverStatus = "Starting (reported over BLE)"
    default: serverStatus = "Unknown"
    }
    let host = endpoint.host ?? pair?.host
    diagnosticAddress = host.map { "\($0):\(MetadataPair.port)" }
    if endpoint.host != nil { discoveryStatus = "Endpoint received over BLE" }
    else if pair != nil { discoveryStatus = "Using saved Wi-Fi endpoint" }
    else { discoveryStatus = "Waiting for a BLE snapshot" }
  }

  private func recordAuthenticated(_ peer: MetadataPair) {
    reachability = .connected
    serverStatus = "Listening (verified over TLS)"
    authenticationStatus = "Verified"
    pairingState.verifyRememberedCredential()
    lastReachabilityError = nil
    diagnosticAddress = "\(peer.host):\(MetadataPair.port)"
  }

  func requestPairingReplacement() { pairingState.requestReplacement() }

  func pair(with pin: String, via ble: BLEManager) {
    if let reason = pairingState.unavailableReason(pin: pin, bluetooth: ble.metadataPairingAvailability) {
      notice = reason
      return
    }
    retry?.cancel()
    refreshAfterCurrent = false
    retryAfterCancel = false
    let getCandidate: () async throws -> MetadataPair = {
      let identity = try MetadataPairingID(bootstrap: await ble.readMetadataPairingBootstrap())
      try Task.checkCancellation()
      let client = MetadataConnection(host: identity.host, pin: identity.pin, authorization: "")
      self.connection = client
      defer { client.close() }
      let exchange = MetadataPINExchange(identity: identity)
      let base = ["X-TailTune-Pairing-Challenge": identity.challenge]
      let (start, challenge) = try await client.get("/v1/pair/start", limit: 2048, method: "POST",
                                                  pairingHeaders: base.merging(exchange.startHeaders) { _, new in new })
      guard start == 200 else { throw MetadataError.invalidData }
      let proof = try exchange.answer(challenge, pin: pin)
      let (finish, result) = try await client.get("/v1/pair/finish", limit: 512, method: "POST",
                                               pairingHeaders: base.merging(proof.headers) { _, new in new })
      guard finish == 200 else { throw MetadataError.invalidData }
      return try proof.verifiedPair(result, identity: identity)
    }
    if task != nil {
      pendingPairing = getCandidate
      pairingState.awaitCheck()
      cancelSync()
    } else {
      beginPairing(getCandidate)
    }
  }

  private func beginPairing(_ getCandidate: @escaping () async throws -> MetadataPair) {
    pairingState.start()
    reachability = .checking
    progress = "Pairing with Samsung…"
    notice = nil
    task = Task {
      defer {
        pairingState.finish()
        if Task.isCancelled && !paired { reachability = .pairingRequired }
        finishCheck()
      }
      do {
        var candidate = try await getCandidate()
        try Task.checkCancellation()
        candidate.preserveCache(from: pair)
        // The authenticated PIN exchange has already finished. Persist its credential
        // independently of a later catalog request being interrupted.
        try MetadataKeychain.save(candidate)
        pair = candidate
        paired = true
        pairingState.acceptCredential()
        missingArtwork.removeAll()
        lastPairingError = nil
        authenticationStatus = "Saved credential, unchecked"
        updateDiagnosticEndpoint()
        do {
          let (peer, manifest, client) = try await connect(candidate)
          try Task.checkCancellation()
          if peer.host != candidate.host {
            try? MetadataKeychain.save(peer)
            pair = peer
          }
          recordAuthenticated(peer)
          await syncAfterConnection(manifest, client: client, authority: peer.cacheAuthority, manual: true)
        } catch {
          if !Task.isCancelled {
            showFailure(error)
            if reachability == .unreachable { scheduleRetry() }
          }
        }
      } catch {
        if !Task.isCancelled { showFailure(error, pairing: true) }
      }
      await updateStats()
    }
  }

  func forgetPairing() {
    guard task == nil else { return }
    guard MetadataKeychain.forget() else { notice = "Could not remove pairing."; return }
    retry?.cancel()
    pair = nil
    paired = false
    pairingState = MetadataPairingState()
    reachability = .pairingRequired
    authenticationStatus = "Unchecked"
    updateDiagnosticEndpoint()
    notice = nil
  }

  func syncNow() {
    retry?.cancel()
    startSync(manual: true)
  }

  private func cancelSync() {
    task?.cancel()
    connection?.close()
  }

  private func startSync(manual: Bool) {
    guard task == nil, !isPairing, let pair else { return }
    reachability = .checking
    progress = "Connecting…"
    notice = nil
    task = Task {
      defer { finishCheck() }
      do {
        let (peer, manifest, client) = try await connect(pair)
        try Task.checkCancellation()
        retryCount = 0
        recordAuthenticated(peer)
        if peer.host != pair.host {
          try? MetadataKeychain.save(peer)
          self.pair = peer
        }
        if manual || automatic {
          await syncAfterConnection(manifest, client: client, authority: peer.cacheAuthority, manual: manual)
        }
      } catch {
        if !Task.isCancelled {
          showFailure(error)
          if reachability == .unreachable { scheduleRetry() }
        }
      }
      await updateStats()
    }
  }

  private func finishCheck() {
    connection?.close()
    connection = nil
    task = nil
    progress = nil
    if let pendingPairing {
      self.pendingPairing = nil
      beginPairing(pendingPairing)
      return
    }
    if retryAfterCancel {
      retryAfterCancel = false
      refreshAfterCurrent = false
      startSync(manual: false)
    } else if refreshAfterCurrent {
      refreshAfterCurrent = false
      recheck()
    }
  }

  private func scheduleRetry() {
    let delays = [2, 6, 15]
    guard foreground, hasWiFi, retryCount < delays.count else { return }
    let delay = delays[retryCount]
    retryCount += 1
    retry?.cancel()
    retry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, self.foreground, self.hasWiFi else { return }
      self.startSync(manual: false)
    }
  }

  private func showFailure(_ error: Error, pairing: Bool = false) {
    reachability = .failure(error)
    let issue = MetadataConnectionIssue.label(error)
    if pairing { lastPairingError = issue }
    else { lastReachabilityError = issue }
    switch error {
    case MetadataError.unauthorized, MetadataError.identityMismatch:
      authenticationStatus = "Rejected"
      if !pairing, paired { pairingState.rejectCredential() }
    default:
      authenticationStatus = pair == nil ? "Unchecked" : "Saved credential, unchecked"
    }
    switch error {
    case MetadataError.permissionDenied:
      notice = "Allow Local Network access for TailTune in iPhone Settings, then tap Retry Connection."
    case MetadataError.pairingBLERequired, MetadataError.pairingBLEUnsupported, MetadataError.pairingPINNeedsReset:
      notice = issue
    case MetadataError.pairingBLEAuthentication:
      notice = "Complete the system Bluetooth pairing prompt on both phones, then retry."
    case MetadataError.pairingClosed:
      notice = "The secure pairing session expired. Tap Pair again."
    case MetadataError.pairingRateLimited:
      notice = "Wait five minutes before trying the PIN again."
    case MetadataError.atsDenied, MetadataError.tlsTrustFailure:
      notice = "iOS could not validate Samsung’s HTTPS certificate. Reconnect to Samsung over Bluetooth and retry."
    case MetadataError.identityMismatch:
      notice = "The server could not prove its identity. Reconnect to your Samsung over Bluetooth before pairing again."
    case MetadataError.unauthorized:
      notice = pairing ? "Check the PIN on Samsung and try again."
        : "Samsung rejected the saved credential. Pair again from Samsung."
    default:
      if reachability == .unreachable, !hasWiFi {
        reachability = .noWiFi
        notice = "Connect your iPhone to a local Wi-Fi network that can reach Samsung."
        return
      }
      switch endpoint.serverStatus {
      case "noAddress": notice = "Connect Samsung to local Wi-Fi or enable a supported hotspot."
      case "disabled": notice = "Enable Wi-Fi Metadata on Samsung and check the saved pairing."
      case "listenFailed": notice = "Samsung could not open port 48332. Check its Wi-Fi Metadata screen and retry."
      default: notice = "Check that TailTune is running on Samsung and that Wi-Fi allows the phones to reach each other. Cached metadata remains available."
      }
    }
  }

  private func syncAfterConnection(
    _ manifest: MetadataManifest, client: MetadataConnection, authority: String, manual: Bool
  ) async {
    do {
      try await fetchMetadata(manifest, client: client, authority: authority, manual: manual)
    } catch {
      guard !Task.isCancelled else { return }
      if MetadataReachability.failure(error) == .authenticationFailed
          || MetadataReachability.failure(error) == .permissionDenied {
        showFailure(error)
      } else {
        notice = "Sync paused. Use Sync Metadata Now to retry. Cached metadata and artwork remain available."
      }
    }
  }

  private func fetchMetadata(
    _ manifest: MetadataManifest, client: MetadataConnection, authority: String, manual: Bool
  ) async throws {
    do {
      try await syncCatalog(manifest, client: client, authority: authority)
    } catch MetadataError.changed {
      let fresh = try await readManifest(client)
      try await syncCatalog(fresh, client: client, authority: authority)
    }
    let moreArtwork = try await syncArtwork(client, limit: manual ? 180 : 65)
    notice = moreArtwork ? "Metadata is current. More artwork is available on the next sync."
      : "Metadata is up to date."
  }

  private func connect(_ pair: MetadataPair) async throws -> (MetadataPair, MetadataManifest, MetadataConnection) {
    let options = endpoint.candidates(savedHost: pair.host)
    var failure: Error = MetadataError.unavailable
    for host in options {
      try Task.checkCancellation()
      diagnosticAddress = "\(host):\(MetadataPair.port)"
      var peer = pair
      peer.host = host
      let client = MetadataConnection(pair: peer)
      connection = client
      do {
        return (peer, try await readManifest(client), client)
      } catch {
        client.close()
        if case MetadataError.permissionDenied = error { throw error }
        if case MetadataError.unauthorized = error { throw error }
        if case MetadataError.identityMismatch = error { failure = error }
        else if MetadataReachability.failure(failure) != .authenticationFailed { failure = error }
      }
    }
    throw failure
  }

  private func readManifest(_ client: MetadataConnection) async throws -> MetadataManifest {
    let (status, bytes) = try await client.get("/v1/manifest", limit: 8192)
    guard status == 200 else { throw MetadataError.unavailable }
    let manifest = try JSONDecoder().decode(MetadataManifest.self, from: bytes)
    try manifest.validate()
    return manifest
  }

  private func syncCatalog(_ manifest: MetadataManifest, client: MetadataConnection, authority: String) async throws {
    try await disk.prepareSync(manifest)
    for (index, hash) in manifest.buckets.enumerated() {
      try Task.checkCancellation()
      progress = "Metadata \(index + 1)/\(manifest.buckets.count)"
      if let cached = await disk.bucketData(hash), metadataHash(cached) == hash { continue }
      let (status, bytes) = try await client.get("/v1/bucket/\(index)/\(hash)", limit: 4_500_000)
      guard status == 200, metadataHash(bytes) == hash else { throw MetadataError.invalidData }
      try await disk.stage(bytes, hash: hash)
    }
    // Avoid publishing an older or mixed revision if the server changed during transfer.
    guard try await readManifest(client) == manifest else { throw MetadataError.changed }
    try Task.checkCancellation()
    snapshot = try await disk.commit(.init(authority: authority, manifest: manifest, date: .now))
  }

  private func syncArtwork(_ client: MetadataConnection, limit: Int) async throws -> Bool {
    guard let snapshot else { return false }
    missingArtwork = missingArtwork.filter { $0.value > Date() }
    defer { artworkRevision += 1 }
    let ids = snapshot.playlists.compactMap(\.artworkID) + snapshot.tracks.values.compactMap(\.artworkID).sorted()
    var visited = Set<String>()
    var needed: [(String, TimeInterval?)] = []
    for id in ids where MetadataPair.hash(id) && visited.insert(id).inserted && missingArtwork[id] == nil {
      try Task.checkCancellation()
      let age = await disk.imageAge(authority: snapshot.authority, id: id, now: .now)
      if (age ?? .infinity) >= 7 * 86400 { needed.append((id, age)) }
    }
    // Prefer missing art, then oldest stored images. Bound work performed per foreground sync.
    let batch = needed.sorted { ($0.1 ?? .infinity) > ($1.1 ?? .infinity) }.prefix(limit)
    for (index, item) in batch.enumerated() {
      try Task.checkCancellation()
      let (id, age) = item
      progress = "Artwork \(index + 1)/\(batch.count)"
      let existing = age == nil ? nil : await disk.image(authority: snapshot.authority, id: id)
      let (status, data) = try await client.get(
        "/v1/art/\(id)", limit: 512_000, etag: existing.map { "\"\(metadataHash($0))\"" }
      )
      try Task.checkCancellation()
      if status == 404 {
        missingArtwork[id] = Date().addingTimeInterval(3600)
      } else if status == 304 {
        await disk.touchImage(authority: snapshot.authority, id: id, now: .now)
      } else if status == 200,
                let image = CGImageSourceCreateWithData(data as CFData, nil),
                let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int,
                (1...384).contains(width), (1...384).contains(height) {
        try await disk.saveImage(data, authority: snapshot.authority, id: id)
        if index % 12 == 0 { artworkRevision += 1 }
      }
    }
    return needed.count > batch.count
  }

  func image(_ id: String) async -> Data? {
    guard let authority = snapshot?.authority else { return nil }
    return await disk.image(authority: authority, id: id)
  }

  func clearArtwork() async {
    guard task == nil else { return }
    do {
      try await disk.clearArtwork()
      artworkRevision += 1
      await updateStats()
    } catch {
      notice = "Could not clear cached artwork."
    }
  }

  private func updateStats() async {
    let stats = await disk.stats()
    let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("TailTune/playlist-metadata-v1.json")
    let legacyBytes = (try? legacy?.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    artworkCount = stats.artwork
    cacheBytes = stats.bytes + legacyBytes
  }
}

extension MetadataSync {
  func details(_ track: Track) -> Track {
    guard var cached = snapshot?.tracks[track.id] else { return track }
    cached.downloaded = track.downloaded
    return cached
  }

  func playlistArt(_ playlist: Playlist) -> String? {
    snapshot?.playlists.first { $0.id == playlist.id }?.artworkID ?? playlist.artworkID
  }
}
