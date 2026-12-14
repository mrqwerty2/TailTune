import Foundation
import XCTest
@testable import TailTuneProtocol

@MainActor
final class MetadataCacheTests: XCTestCase {
  private let pin = String(repeating: "a", count: 64)
  private let empty = String(repeating: "b", count: 64)
  private let first = String(repeating: "c", count: 64)
  private let update = String(repeating: "d", count: 64)

  func testLegacyAndExtendedTrackDecode() throws {
    let legacy = try JSONDecoder().decode(Track.self, from: Data(#"{"id":"nav:1","title":"Track"}"#.utf8))
    XCTAssertNil(legacy.artworkID)
    let extended = try JSONDecoder().decode(Track.self, from: Data(
      #"{"id":"nav:1","title":"Track","artist":"Artist","album":"Album","albumID":"a","trackNumber":3}"#.utf8
    ))
    XCTAssertEqual(extended.albumID, "a")
    XCTAssertEqual(extended.artist, "Artist")
    XCTAssertEqual(extended.trackNumber, 3)
  }

  func testPairingOnlyAcceptsPrivateScopedEndpointsAndFullSecrets() {
    let token = String(repeating: "t", count: 43)
    XCTAssertEqual(MetadataPair(code: "TT14.192.168.43.1:48332:\(pin).\(token)")?.host, "192.168.43.1")
    for host in ["8.8.8.8", "172.32.0.1", "localhost", "192.168.43.01", "10.0.0.1@10.0.0.2"] {
      XCTAssertNil(MetadataPair(code: "TT14.\(host):48332:\(pin).\(token)"))
    }
    XCTAssertNil(MetadataPair(code: "TT14."))
    XCTAssertNil(MetadataPair(code: "TT14.10.0.0.2:443:\(pin).\(token)"))
    XCTAssertNil(MetadataPair(code: "TT14.10.0.0.2:48332:\(pin).short"))
  }

  func testRestoresOfflinePlaylistOrderDuplicateTracksAndSearch() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = MetadataDisk(root: root)
    try await stageBase(disk)
    _ = try await disk.commit(revision(first))
    let restored = try await MetadataDisk(root: root).restore()
    XCTAssertEqual(restored?.tracks(in: "navplaylist:list")?.map(\.id), ["nav:2", "nav:1", "nav:2"])
    XCTAssertEqual(restored?.search("Artist").map(\.id), ["nav:1"])
    XCTAssertEqual(restored?.authority, pin)
  }

  func testInterruptedIncrementalSyncKeepsActiveDataAndReusesUnchangedBuckets() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = MetadataDisk(root: root)
    try await stageBase(disk)
    _ = try await disk.commit(revision(first))
    try await disk.prepareSync(revision(update).manifest)
    let preserved = await disk.bucketData(empty)
    let offlineBefore = try await disk.restore()
    XCTAssertNotNil(preserved)
    XCTAssertEqual(offlineBefore?.tracks["nav:2"]?.title, "Old title")
    do {
      _ = try await disk.commit(revision(update))
      XCTFail("An incomplete revision was published")
    } catch {}
    let resumed = MetadataDisk(root: root)
    try await resumed.stage(encode(title: "Updated", order: ["nav:2"]), hash: update)
    _ = try await resumed.commit(revision(update))
    let offlineAfter = try await disk.restore()
    let obsolete = await disk.bucketData(first)
    XCTAssertEqual(offlineAfter?.tracks["nav:2"]?.title, "Updated")
    XCTAssertEqual(offlineAfter?.tracks(in: "navplaylist:list")?.count, 1)
    XCTAssertNil(obsolete)
  }

  func testRejectsMixedPlaylistWithMissingTrack() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = MetadataDisk(root: root)
    try await stageBase(disk)
    _ = try await disk.commit(revision(first))
    try await disk.stage(encode(title: "Mixed", order: ["nav:unavailable"]), hash: update)
    do {
      _ = try await disk.commit(revision(update))
      XCTFail("Published a dangling playlist reference")
    } catch {}
    let restored = try await disk.restore()
    XCTAssertEqual(restored?.tracks["nav:2"]?.title, "Old title")
  }

  func testArtworkDeduplicatesPersistsAndClearsWithoutChangingMetadata() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = MetadataDisk(root: root)
    try await stageBase(disk)
    _ = try await disk.commit(revision(first))
    try await disk.saveImage(Data([1]), authority: pin, id: first)
    try await disk.saveImage(Data([2]), authority: pin, id: first)
    let restarted = MetadataDisk(root: root)
    let stats = await restarted.stats()
    let image = await restarted.image(authority: pin, id: first)
    let foreign = await restarted.image(authority: update, id: first)
    XCTAssertEqual(stats.artwork, 1)
    XCTAssertEqual(image, Data([2]))
    XCTAssertNil(foreign)
    try await restarted.clearArtwork()
    let after = await restarted.stats()
    let preserved = try await restarted.restore()
    XCTAssertEqual(after.artwork, 0)
    XCTAssertEqual(preserved?.tracks.count, 2)
  }

  func testArtworkEvictsOldestAtStorageLimit() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = MetadataDisk(root: root)
    try await disk.saveImage(Data([1, 2]), authority: pin, id: first, limit: 3)
    await disk.touchImage(authority: pin, id: first, now: .distantPast)
    try await disk.saveImage(Data([3, 4]), authority: pin, id: update, limit: 3)
    let old = await disk.image(authority: pin, id: first)
    let current = await disk.image(authority: pin, id: update)
    XCTAssertNil(old)
    XCTAssertEqual(current, Data([3, 4]))
  }

  private func revision(_ changed: String) -> MetadataDisk.Revision {
    MetadataDisk.Revision(
      authority: pin, manifest: MetadataManifest(version: 1, buckets: [changed] + Array(repeating: empty, count: 63)),
      date: .now
    )
  }

  private func stageBase(_ disk: MetadataDisk) async throws {
    try await disk.stage(JSONEncoder().encode(MetadataBucket(tracks: [], playlists: [])), hash: empty)
    try await disk.stage(encode(title: "Old title", order: ["nav:2", "nav:1", "nav:2"]), hash: first)
  }

  private func encode(title: String, order: [String]) throws -> Data {
    try JSONEncoder().encode(MetadataBucket(
      tracks: [
        Track(id: "nav:1", title: "First", artist: "Artist", album: "Album", durationMs: 10, downloaded: nil),
        Track(id: "nav:2", title: title, artist: "Someone else", album: "Album", durationMs: 20, downloaded: nil)
      ],
      playlists: [
        MetadataPlaylist(id: "navplaylist:list", name: "List", songCount: order.count, artworkID: nil,
                         position: 0, trackIDs: order)
      ]
    ))
  }

  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  }
}
