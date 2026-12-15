import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
  @Published private(set) var snapshot: Snapshot?
  @Published private var batteryReading: BatteryReading?
  @Published var queue: [Track] = []
  @Published var playlists: [Playlist] = []
  @Published var searchResults: [Track] = []
  @Published var selectedPlaylistTracks: [Track] = []
  @Published var selectedPlaylist: Playlist?
  @Published var playlistHasMore = false
  @Published var searchText = ""
  @Published var isBusy = false
  @Published var errorMessage: String?

  let ble = BLEManager()
  let metadata = MetadataSync()
  @Published private(set) var lastTrack: Track?

  var visiblePlaylists: [Playlist] {
    guard !ble.connectionState.isReady, let cached = metadata.snapshot else { return playlists }
    let all = Playlist(id: "navidrome", name: "All Navidrome songs", songCount: cached.tracks.count)
    return cached.playlists.map(\.playlist) + [all] + playlists.filter { $0.id == "downloaded" }
  }

  var legacyCachedTrackCount: Int {
    Set(playlistCache.values.flatMap { $0.tracks.map(\.id) }).count
  }

  var presentationTrack: Track? {
    ble.connectionState.isReady ? snapshot?.playback.current : lastTrack
  }

  var visiblePlaylistTracks: [Track] {
    if !ble.connectionState.isReady, let id = selectedPlaylist?.id,
       let tracks = metadata.snapshot?.tracks(in: id) { return tracks }
    return selectedPlaylistTracks
  }
  private var cancellables: Set<AnyCancellable> = []
  private var progressTimer: Timer?
  private var isForeground = false
  private var foregroundRefresh: Task<Void, Never>?
  private var localPositionMs = 0
  private var lastPositionTick = Date()

  // Cache only Navidrome metadata. Audio files remain on Samsung.
  private var playlistCache: [String: CachedPlaylist] = [:]
  private let playlistCacheFreshness: TimeInterval = 5 * 60
  private var playlistCatalogRequestID = UUID()
  private var hasAuthoritativePlaylistCatalog = false
  private var playlistRequestID = UUID()
  private var pendingPlaylistPage: UUID?
  @Published var playlistIsRefreshing = false

  private var playlistCacheURL: URL? {
    guard let support = FileManager.default.urls(
      for: .applicationSupportDirectory, in: .userDomainMask
    ).first else { return nil }
    return support.appendingPathComponent("TailTune", isDirectory: true)
      .appendingPathComponent("playlist-metadata-v1.json")
  }

  private func restorePlaylistCache() {
    guard let url = playlistCacheURL,
          let data = try? Data(contentsOf: url),
          let cache = try? JSONDecoder().decode(DiskPlaylistCache.self, from: data)
    else { return }
    playlists = cache.playlists
    playlistCache = cache.entries
  }

  private func savePlaylistCache() {
    guard let url = playlistCacheURL else { return }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
      )
      let data = try JSONEncoder().encode(
        DiskPlaylistCache(playlists: playlists, entries: playlistCache)
      )
      try data.write(to: url, options: .atomic)
    } catch {
      NSLog("TailTune playlist metadata cache could not be saved: %@", String(describing: error))
    }
  }

  init() {
    restorePlaylistCache()
    if let data = UserDefaults.standard.data(forKey: "lastDisplayedTrack") {
      lastTrack = try? JSONDecoder().decode(Track.self, from: data)
    }
    ble.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)
    ble.onReady = { [weak self] in self?.refreshForegroundSession() }
    ble.onEvent = { [weak self] event in
      self?.handle(event: event)
    }

    ble.$connectionState
      .sink { [weak self] state in
        guard let self else { return }
        if !state.isReady {
          self.stopForegroundRefresh()
          self.snapshot = nil
          self.queue = []
          // Keep cached playlist metadata visible while the Samsung is offline.
          self.playlistCatalogRequestID = UUID()
          self.invalidatePlaylistRequests()
          self.searchResults = []
        }
      }
      .store(in: &cancellables)
  }

  func setForeground(_ active: Bool) {
    guard isForeground != active else { return }
    isForeground = active
    ble.setForeground(active)
    metadata.setForeground(active)
    if active { refreshForegroundSession() } else { stopForegroundRefresh() }
  }

  private func refreshForegroundSession() {
    guard isForeground, ble.connectionState.isReady else { return }
    foregroundRefresh?.cancel()
    foregroundRefresh = Task { [weak self] in
      guard let self, self.isForeground, !Task.isCancelled else { return }
      await self.refreshAll(refreshSelected: true)
    }
  }

  private func stopForegroundRefresh() {
    foregroundRefresh?.cancel()
    foregroundRefresh = nil
    stopProgressTimer()
  }

  var displayedPositionMs: Int {
    guard let playback = snapshot?.playback else { return 0 }
    if playback.isPlaying { return min(localPositionMs, max(playback.durationMs, 0)) }
    return playback.positionMs
  }

  func batteryStatus(now: ContinuousClock.Instant = .now) -> BatteryReading.Status {
    guard ble.hasRememberedDevice, let batteryReading else { return .unavailable }
    let session = ble.readySession
    return batteryReading.status(
      connectedPeripheralID: session?.peripheralID, connectedSessionID: session?.id, now: now
    )
  }

  private func applySnapshot(_ value: Snapshot, sessionID: UUID) {
    guard let session = ble.readySession, session.id == sessionID else { return }
    snapshot = value
    metadata.updateBLEEndpoint(value.device, session: sessionID)
    if let track = value.playback.current, track != lastTrack {
      lastTrack = track
      if let data = try? JSONEncoder().encode(track) {
        UserDefaults.standard.set(data, forKey: "lastDisplayedTrack")
      }
    }
    batteryReading = BatteryReading.Values(value.device).map {
      BatteryReading(values: $0, peripheralID: session.peripheralID, sessionID: session.id,
                     receivedAt: .now)
    }
    syncLocalProgress()
  }

  func refreshAll(refreshSelected: Bool = false) async {
    guard let sessionID = ble.readySession?.id else { return }
    isBusy = true
    defer { isBusy = false }
    async let libraryRefresh: Void = refreshPlaylists(refreshSelected: refreshSelected)
    do {
      async let snapshotValue = ble.request(op: "snapshot")
      async let queueValue = ble.request(
        op: "queue", args: ["offset": .int(0), "limit": .int(100)])
      let latest = try await snapshotValue.decode(Snapshot.self)
      guard ble.readySession?.id == sessionID, !Task.isCancelled else { return }
      applySnapshot(latest, sessionID: sessionID)
      let queueJSON = try await queueValue
      guard ble.readySession?.id == sessionID, !Task.isCancelled else { return }
      queue = try queueJSON.decode(TrackPage.self).items
      errorMessage = snapshot?.error
    } catch {
      if !Task.isCancelled { errorMessage = error.localizedDescription }
    }
    await libraryRefresh
  }

  func refreshSnapshot() async {
    guard let sessionID = ble.readySession?.id else { return }
    do {
      let latest = try await ble.request(op: "snapshot").decode(Snapshot.self)
      guard !Task.isCancelled else { return }
      applySnapshot(latest, sessionID: sessionID)
    } catch {
      if ble.readySession?.id == sessionID, !Task.isCancelled {
        errorMessage = error.localizedDescription
      }
    }
  }

  func control(_ action: String, value: Int? = nil) async {
    var args: [String: JSONValue] = ["action": .string(action)]
    if let value { args["value"] = .int(value) }
    do {
      _ = try await ble.request(op: "control", args: args)
      await refreshSnapshot()
      if ["next", "previous"].contains(action) { await refreshQueue() }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func seek(to milliseconds: Int) async {
    await control("seek", value: max(0, milliseconds))
  }

  func setVolume(_ percent: Int) async {
    await control("volume", value: min(100, max(0, percent)))
  }

  func refreshQueue() async {
    do {
      let page: TrackPage = try await ble.request(
        op: "queue",
        args: ["offset": .int(0), "limit": .int(100)]
      ).decode(TrackPage.self)
      queue = page.items
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func invalidatePlaylistRequests() {
    playlistRequestID = UUID()
    pendingPlaylistPage = nil
    playlistIsRefreshing = false
  }

  func closePlaylist(_ id: String) {
    guard selectedPlaylist?.id == id else { return }
    invalidatePlaylistRequests()
    selectedPlaylist = nil
    selectedPlaylistTracks = []
    playlistHasMore = false
  }

  private func trackPage(id: String, offset: Int) async throws -> TrackPage {
    try await ble.request(
      op: "playlist_tracks",
      args: ["id": .string(id), "offset": .int(offset), "limit": .int(200)]
    ).decode(TrackPage.self)
  }

  private func isCurrentPlaylistRequest(_ requestID: UUID) -> Bool {
    playlistRequestID == requestID && ble.connectionState.isReady && !Task.isCancelled
  }

  private func publishPlaylist(_ playlist: Playlist, entry: CachedPlaylist) {
    playlistCache[playlist.id] = entry
    selectedPlaylistTracks = entry.tracks
    playlistHasMore = entry.hasMore
    savePlaylistCache()
  }

  func loadPlaylist(_ playlist: Playlist, forceRefresh: Bool = false) async {
    await loadPlaylist(playlist, forceRefresh: forceRefresh, loadNextPage: false)
  }

  private func loadPlaylist(
    _ requested: Playlist, forceRefresh: Bool, loadNextPage: Bool
  ) async {
    guard let playlist = visiblePlaylists.first(where: { $0.id == requested.id }) ??
      (hasAuthoritativePlaylistCatalog ? nil : requested) else { return }
    invalidatePlaylistRequests()
    let requestID = playlistRequestID
    selectedPlaylist = playlist
    let cached = playlistCache[playlist.id]
    selectedPlaylistTracks = cached?.tracks ?? []
    playlistHasMore = cached?.hasMore ?? false

    guard ble.connectionState.isReady else { return }
    if !forceRefresh, let cached, cached.total != nil,
       cached.songCount == playlist.songCount,
       Date().timeIntervalSince(cached.fetchedAt) < playlistCacheFreshness {
      return
    }

    playlistIsRefreshing = true
    defer {
      if playlistRequestID == requestID { playlistIsRefreshing = false }
    }
    do {
      // Stage fresh pages for the loaded window. A failed second page must not replace
      // the cache with a short prefix, and matching first-page IDs do not validate a tail.
      let window = (cached?.tracks.count ?? 0) + (loadNextPage ? 1 : 0)
      let pages = try await PlaylistPages<Track>.refresh(covering: window) {
        offset in
        guard self.isCurrentPlaylistRequest(requestID) else { throw CancellationError() }
        let page = try await self.trackPage(id: playlist.id, offset: offset)
        return (page.items, page.offset, page.total, page.hasMore)
      }
      guard isCurrentPlaylistRequest(requestID) else { return }
      publishPlaylist(playlist, entry: CachedPlaylist(
        tracks: pages.items, hasMore: pages.hasMore, songCount: playlist.songCount,
        fetchedAt: Date(), total: pages.total
      ))
    } catch {
      guard isCurrentPlaylistRequest(requestID) else { return }
      errorMessage = error.localizedDescription
    }
  }

  func loadMorePlaylist() async {
    guard let playlist = selectedPlaylist, let cached = playlistCache[playlist.id],
          cached.hasMore, !playlistIsRefreshing, ble.connectionState.isReady,
          pendingPlaylistPage == nil else { return }
    if cached.total == nil || cached.songCount != playlist.songCount ||
       Date().timeIntervalSince(cached.fetchedAt) >= playlistCacheFreshness {
      await loadPlaylist(playlist, forceRefresh: true, loadNextPage: true)
      return
    }
    let requestID = playlistRequestID
    pendingPlaylistPage = requestID
    defer {
      if pendingPlaylistPage == requestID { pendingPlaylistPage = nil }
    }
    do {
      let page = try await trackPage(id: playlist.id, offset: cached.tracks.count)
      guard isCurrentPlaylistRequest(requestID) else { return }
      if page.total != cached.total {
        // The offset may now point past the end. Rebuild the loaded window from page zero.
        await loadPlaylist(playlist, forceRefresh: true, loadNextPage: true)
        return
      }
      var pages = PlaylistPages(items: cached.tracks, hasMore: cached.hasMore, total: cached.total)
      try pages.append(page.items, offset: page.offset, total: page.total, hasMore: page.hasMore)
      publishPlaylist(playlist, entry: CachedPlaylist(
        tracks: pages.items, hasMore: pages.hasMore, songCount: cached.songCount,
        fetchedAt: cached.fetchedAt, total: pages.total
      ))
    } catch {
      guard isCurrentPlaylistRequest(requestID) else { return }
      errorMessage = error.localizedDescription
    }
  }

  func playPlaylist(_ playlist: Playlist, index: Int = 0) async {
    guard ble.connectionState.isReady else {
      errorMessage = "Connect to your Samsung to start playback."
      return
    }
    do {
      _ = try await ble.request(
        op: "play_playlist",
        args: ["id": .string(playlist.id), "index": .int(max(0, index))]
      )
      await refreshAll()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func playTrack(_ track: Track) async {
    do {
      _ = try await ble.request(op: "play_track", args: ["id": .string(track.id)])
      await refreshAll()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func addToQueue(_ track: Track) async {
    do {
      _ = try await ble.request(op: "queue_add", args: ["id": .string(track.id)])
      await refreshQueue()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func search() async {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      searchResults = []
      return
    }
    let cached = metadata.snapshot?.search(query) ?? []
    guard ble.connectionState.isReady else { searchResults = cached; return }
    do {
      let page: TrackPage = try await ble.request(
        op: "search",
        args: ["q": .string(query), "offset": .int(0), "limit": .int(100)]
      ).decode(TrackPage.self)
      guard query == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
      searchResults = page.items
    } catch {
      guard query == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
      if metadata.snapshot != nil { searchResults = cached }
      else { errorMessage = error.localizedDescription }
    }
  }

  func dismissError() {
    errorMessage = nil
  }

  private func handle(event: TailTuneRPCEvent) {
    do {
      switch event.event {
      case "state":
        if let data = event.data, let sessionID = ble.readySession?.id {
          applySnapshot(try data.decode(Snapshot.self), sessionID: sessionID)
        }
      case "queue_changed":
        if isForeground { Task { @MainActor in await refreshQueue() } }
      case "library_changed":
        metadata.libraryChanged()
        // Reject outstanding results as soon as the server reports a library change.
        playlistCatalogRequestID = UUID()
        invalidatePlaylistRequests()
        playlistCache = playlistCache.mapValues { entry in
          var stale = entry
          stale.fetchedAt = .distantPast
          return stale
        }
        savePlaylistCache()
        if isForeground { Task { @MainActor in await refreshPlaylists() } }
      default:
        break
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func refreshPlaylists(refreshSelected: Bool = false) async {
    guard ble.connectionState.isReady else { return }
    let requestID = UUID()
    playlistCatalogRequestID = requestID
    do {
      let pages = try await PlaylistPages<Playlist>.refresh(covering: .max) { offset in
        guard self.playlistCatalogRequestID == requestID, self.ble.connectionState.isReady
        else { throw CancellationError() }
        let page = try await self.ble.request(
          op: "list_playlists", args: ["offset": .int(offset), "limit": .int(100)]
        ).decode(PlaylistPage.self)
        return (page.items, page.offset, page.total, page.hasMore)
      }
      guard playlistCatalogRequestID == requestID, ble.connectionState.isReady,
            !Task.isCancelled else { return }
      let updated = try DiskPlaylistCache(playlists: playlists, entries: playlistCache)
        .replacingCatalog(with: pages.items)
      hasAuthoritativePlaylistCatalog = true
      playlists = updated.playlists
      playlistCache = updated.entries
      savePlaylistCache()
      if let selected = selectedPlaylist {
        if let current = playlists.first(where: { $0.id == selected.id }) {
          let changed = current.songCount != selected.songCount
          let stale = playlistCache[current.id]?.fetchedAt == .distantPast
          if refreshSelected || changed || stale { await loadPlaylist(current, forceRefresh: true) }
        } else {
          closePlaylist(selected.id)
        }
      }
    } catch {
      guard playlistCatalogRequestID == requestID, ble.connectionState.isReady,
            !Task.isCancelled else { return }
      errorMessage = error.localizedDescription
    }
  }

  private func syncLocalProgress() {
    localPositionMs = snapshot?.playback.positionMs ?? 0
    lastPositionTick = Date()
    if isForeground, snapshot?.playback.isPlaying == true {
      startProgressTimer()
    } else {
      stopProgressTimer()
    }
  }

  private func startProgressTimer() {
    if progressTimer != nil { return }
    progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in
        guard self.snapshot?.playback.isPlaying == true else { return }
        let now = Date()
        let elapsed = Int(now.timeIntervalSince(self.lastPositionTick) * 1000)
        self.lastPositionTick = now
        self.localPositionMs += max(elapsed, 0)
        self.objectWillChange.send()
      }
    }
  }

  private func stopProgressTimer() {
    progressTimer?.invalidate()
    progressTimer = nil
  }
}
