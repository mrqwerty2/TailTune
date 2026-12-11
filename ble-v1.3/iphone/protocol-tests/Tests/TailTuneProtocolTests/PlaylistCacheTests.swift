import Foundation
import XCTest

@testable import TailTuneProtocol

final class PlaylistCacheTests: XCTestCase {
  private enum FetchError: Error { case disconnected }

  private func track(_ id: String) -> Track {
    Track(id: id, title: id, artist: nil, album: nil, durationMs: nil, downloaded: nil)
  }

  func testShorterTerminalPageReplacesOldTailAndHasMore() async throws {
    let tracks = [track("A"), track("B")]
    let refreshed = try await PlaylistPages<Track>.refresh(covering: 5) { offset in
      XCTAssertEqual(offset, 0)
      return (tracks, 0, 2, false)
    }
    XCTAssertEqual(refreshed.items, tracks)
    XCTAssertFalse(refreshed.hasMore)
    XCTAssertEqual(refreshed.total, 2)
  }

  func testEmptyPlaylistClearsPreviouslyLoadedTracks() async throws {
    let refreshed = try await PlaylistPages<Track>.refresh(covering: 5) { _ in
      ([], 0, 0, false)
    }
    XCTAssertEqual(refreshed.items, [])
    XCTAssertFalse(refreshed.hasMore)
  }

  func testRefreshRevalidatesAdditionalPagesAndPreservesDuplicateOrder() async throws {
    let a = track("A"), b = track("B"), c = track("C")
    var offsets: [Int] = []
    let refreshed = try await PlaylistPages<Track>.refresh(covering: 4) { offset in
      offsets.append(offset)
      return offset == 0 ? ([a, a], 0, 4, true) : ([c, b], 2, 4, false)
    }
    XCTAssertEqual(offsets, [0, 2])
    XCTAssertEqual(refreshed.items, [a, a, c, b])
    XCTAssertFalse(refreshed.hasMore)
  }

  func testPartialPaginationKeepsMoreAndAppendPreservesDuplicateAtBoundary() async throws {
    let a = track("A"), b = track("B")
    var refreshed = try await PlaylistPages<Track>.refresh(covering: 0) { offset in
      XCTAssertEqual(offset, 0)
      return ([a, b], 0, 4, true)
    }
    XCTAssertTrue(refreshed.hasMore)
    try refreshed.append([b, a], offset: 2, total: 4, hasMore: false)
    XCTAssertEqual(refreshed.items, [a, b, b, a])
    XCTAssertFalse(refreshed.hasMore)
  }

  func testLoadMoreCanRevalidatePrefixAndExtendWithoutTotal() async throws {
    let a = track("A"), b = track("B"), c = track("C")
    var offsets: [Int] = []
    let refreshed = try await PlaylistPages<Track>.refresh(covering: 3) { offset in
      offsets.append(offset)
      return offset == 0 ? ([b, a], 0, nil, true) : ([a, c], 2, nil, false)
    }
    XCTAssertEqual(offsets, [0, 2])
    XCTAssertEqual(refreshed.items, [b, a, a, c])
    XCTAssertFalse(refreshed.hasMore)
  }

  func testShortenedPlaylistCanEndBeforePreviouslyLoadedWindow() async throws {
    let a = track("A"), b = track("B")
    let refreshed = try await PlaylistPages<Track>.refresh(covering: 5) { offset in
      offset == 0 ? ([a, b], 0, 3, true) : ([b], 2, 3, false)
    }
    XCTAssertEqual(refreshed.items, [a, b, b])
    XCTAssertFalse(refreshed.hasMore)
  }

  func testFailedSecondPageDoesNotPublishShortPrefix() async throws {
    let a = track("A"), b = track("B"), c = track("C"), d = track("D")
    var published = [a, b, c, d]
    do {
      published = try await PlaylistPages<Track>.refresh(covering: published.count) { offset in
        if offset == 0 { return ([b, a], 0, 4, true) }
        throw FetchError.disconnected
      }.items
      XCTFail("Expected the refresh to fail")
    } catch FetchError.disconnected {
      XCTAssertEqual(published, [a, b, c, d])
    }
  }

  func testInconsistentPageLeavesExistingPrefixIntact() throws {
    let a = track("A"), b = track("B")
    var pages = PlaylistPages(items: [a, b], hasMore: true, total: 4)
    XCTAssertThrowsError(try pages.append([b], offset: 1, total: 4, hasMore: true))
    XCTAssertThrowsError(try pages.append([b], offset: 2, total: 3, hasMore: false))
    XCTAssertThrowsError(try pages.append([], offset: 2, total: 4, hasMore: true))
    XCTAssertEqual(pages.items, [a, b])
    XCTAssertTrue(pages.hasMore)
  }

  func testCompleteCatalogReordersAndPrunesRemovedEntries() throws {
    let a = Playlist(id: "a", name: "A", songCount: 1)
    let b = Playlist(id: "b", name: "B", songCount: 1)
    let c = Playlist(id: "c", name: "C", songCount: 1)
    let d = Playlist(id: "d", name: "D", songCount: 1)
    let entry = CachedPlaylist(
      tracks: [track("A")], hasMore: false, songCount: 1, fetchedAt: Date(), total: 1
    )
    let cache = DiskPlaylistCache(playlists: [a, b, c], entries: ["a": entry, "b": entry, "c": entry])
    let updated = try cache.replacingCatalog(with: [c, d, a])
    XCTAssertEqual(updated.playlists, [c, d, a])
    XCTAssertEqual(Set(updated.entries.keys), ["a", "c"])
    XCTAssertThrowsError(try cache.replacingCatalog(with: [a, a]))
  }

  func testOriginalOnDiskSchemaStillDecodes() throws {
    let data = Data("""
      {"playlists":[{"id":"p","name":"Playlist","songCount":2}],"entries":{"p":{
        "tracks":[{"id":"a","title":"A"},{"id":"a","title":"A"}],
        "hasMore":false,"songCount":2,"fetchedAt":0
      }}}
      """.utf8)
    let cache = try JSONDecoder().decode(DiskPlaylistCache.self, from: data)
    XCTAssertEqual(cache.entries["p"]?.tracks.map(\.id), ["a", "a"])
    XCTAssertEqual(cache.entries["p"]?.tracks.map(\.title), ["A", "A"])
    XCTAssertNil(cache.entries["p"]?.total)
  }
}
