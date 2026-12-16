import Foundation

// Keep the v1.4 disk keys and filename. A missing total marks a legacy entry for revalidation.
struct CachedPlaylist: Codable {
  let tracks: [Track]
  let hasMore: Bool
  let songCount: Int?
  var fetchedAt: Date
  let total: Int?
}

struct DiskPlaylistCache: Codable {
  let playlists: [Playlist]
  let entries: [String: CachedPlaylist]

  func replacingCatalog(with catalog: [Playlist]) throws -> DiskPlaylistCache {
    let ids = Set(catalog.map(\.id))
    guard ids.count == catalog.count else { throw PlaylistPagingError.inconsistentPage }
    return DiskPlaylistCache(playlists: catalog, entries: entries.filter { ids.contains($0.key) })
  }
}

enum PlaylistPagingError: LocalizedError {
  case inconsistentPage

  var errorDescription: String? { "The playlist changed while loading. Refresh to try again." }
}

/// Stages a contiguous result until its caller has verified the required window.
struct PlaylistPages<Item> {
  private(set) var items: [Item]
  private(set) var hasMore: Bool
  private(set) var total: Int?

  init(items: [Item] = [], hasMore: Bool = true, total: Int? = nil) {
    self.items = items
    self.hasMore = hasMore
    self.total = total
  }

  mutating func append(_ batch: [Item], offset: Int, total: Int?, hasMore: Bool) throws {
    let end = items.count + batch.count
    guard self.hasMore, offset == items.count, !hasMore || !batch.isEmpty,
          self.total == nil || total == nil || self.total == total,
          total.map({ hasMore ? end < $0 : end == $0 }) ?? true
    else { throw PlaylistPagingError.inconsistentPage }
    items.append(contentsOf: batch)
    self.total = total ?? self.total
    self.hasMore = hasMore
  }

  /// Verify at least the previously loaded prefix, unless the server now ends sooner.
  static func refresh(
    covering previousCount: Int,
    fetch: (Int) async throws -> (items: [Item], offset: Int, total: Int?, hasMore: Bool)
  ) async throws -> Self {
    var pages = Self()
    repeat {
      try Task.checkCancellation()
      let page = try await fetch(pages.items.count)
      try pages.append(page.items, offset: page.offset, total: page.total, hasMore: page.hasMore)
    } while pages.hasMore && pages.items.count < previousCount
    try Task.checkCancellation()
    return pages
  }
}
