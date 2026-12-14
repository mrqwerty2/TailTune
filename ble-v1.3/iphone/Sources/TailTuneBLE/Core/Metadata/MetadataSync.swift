import Combine
import Foundation
import ImageIO
import Network

@MainActor
final class MetadataSync: ObservableObject {
  @Published private(set) var automatic = UserDefaults.standard.bool(forKey: "automaticWiFiMetadata")
  @Published private(set) var snapshot: MetadataSnapshot?
  @Published private(set) var paired = false
  @Published private(set) var reachable = false
  @Published private(set) var hasWiFi = false
  @Published private(set) var progress: String?
  @Published private(set) var notice: String?
  @Published private(set) var artworkCount = 0
  @Published private(set) var cacheBytes = 0
  @Published private(set) var artworkRevision = 0

  private let disk: MetadataDisk
  private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
  private var pair = MetadataKeychain.load()
  private var hostHint: String?
  private var foreground = false
  private var lastAttempt = Date.distantPast
  private var task: Task<Void, Never>?
  private var libraryRefresh: Task<Void, Never>?
  private var refreshAfterCurrent = false
  private var connection: MetadataConnection?
  private var missingArtwork: [String: Date] = [:]

  init() {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    disk = MetadataDisk(root: base.appendingPathComponent("TailTune/metadata-v1", isDirectory: true))
    paired = pair != nil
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
    if active { autoSync() }
    else {
      libraryRefresh?.cancel()
      refreshAfterCurrent = false
      cancelSync()
    }
  }

  func setAutomatic(_ enabled: Bool) {
    automatic = enabled
    UserDefaults.standard.set(enabled, forKey: "automaticWiFiMetadata")
    if enabled { autoSync(force: true) }
  }

  private func wifiChanged(_ available: Bool) {
    guard available != hasWiFi else { return }
    hasWiFi = available
    if available { autoSync(force: true) }
    else {
      reachable = false
      cancelSync()
    }
  }

  func updateBLEHost(_ host: String?) {
    guard let host, MetadataPair.privateHost(host), hostHint != host else { return }
    hostHint = host
    autoSync(force: Date().timeIntervalSince(lastAttempt) >= 30)
  }

  func libraryChanged() {
    guard automatic, foreground else { return }
    libraryRefresh?.cancel()
    libraryRefresh = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      guard let self, self.foreground, self.automatic, self.hasWiFi else { return }
      if self.task == nil { self.autoSync(force: true) }
      else { self.refreshAfterCurrent = true }
    }
  }

  private func autoSync(force: Bool = false) {
    guard automatic, foreground, hasWiFi,
          force || Date().timeIntervalSince(lastAttempt) >= 600 else { return }
    startSync(manual: false)
  }

  func pairWithCode(_ code: String) {
    guard task == nil else { return }
    guard let value = MetadataPair(code: code) else {
      notice = "Enter the pairing code from TailTune on Samsung."
      return
    }
    do {
      try MetadataKeychain.save(value)
      hostHint = nil
      missingArtwork.removeAll()
      pair = value
      paired = true
      reachable = false
      startSync(manual: true)
    } catch {
      notice = "Could not save Wi-Fi pairing."
    }
  }

  func forgetPairing() {
    guard task == nil else { return }
    guard MetadataKeychain.forget() else { notice = "Could not remove pairing."; return }
    pair = nil
    paired = false
    hostHint = nil
    reachable = false
    notice = nil
  }

  func syncNow() { startSync(manual: true) }

  private func cancelSync() {
    task?.cancel()
    connection?.close()
  }

  private func startSync(manual: Bool) {
    guard task == nil, let pair else { return }
    lastAttempt = Date()
    progress = "Connecting…"
    notice = nil
    task = Task {
      defer {
        connection?.close()
        connection = nil
        task = nil
        progress = nil
        if refreshAfterCurrent {
          refreshAfterCurrent = false
          autoSync(force: true)
        }
      }
      do {
        let (peer, manifest, client) = try await connect(pair)
        reachable = true
        if peer.host != pair.host {
          try? MetadataKeychain.save(peer)
          self.pair = peer
        }
        do {
          try await syncCatalog(manifest, client: client, authority: peer.pin)
        } catch MetadataError.changed {
          let fresh = try await readManifest(client)
          try await syncCatalog(fresh, client: client, authority: peer.pin)
        }
        let moreArtwork = try await syncArtwork(client, limit: manual ? 180 : 65)
        notice = moreArtwork ? "Metadata is current. More artwork is available on the next sync."
          : "Metadata is up to date."
      } catch {
        if !Task.isCancelled {
          reachable = false
          if case MetadataError.unauthorized = error {
            notice = "Wi-Fi pairing was revoked. Get a new code from Samsung."
          } else {
            notice = "Sync paused. Check Wi-Fi, Local Network permission and Samsung. Cached metadata is available."
          }
        }
      }
      await updateStats()
    }
  }

  private func connect(_ pair: MetadataPair) async throws -> (MetadataPair, MetadataManifest, MetadataConnection) {
    let options = hostHint.map { $0 == pair.host ? [pair.host] : [$0, pair.host] } ?? [pair.host]
    var failure: Error = MetadataError.unavailable
    for host in options {
      try Task.checkCancellation()
      var peer = pair
      peer.host = host
      let client = MetadataConnection(pair: peer)
      connection = client
      do {
        return (peer, try await readManifest(client), client)
      } catch {
        client.close()
        failure = error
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
