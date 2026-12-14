import Foundation

enum MetadataError: Error {
  case invalidData, changed, unauthorized, unavailable
}

struct MetadataPair: Codable, Equatable, Sendable {
  var host: String
  let pin: String
  let token: String
  static let port = 48332

  init?(code: String) {
    let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard code.hasPrefix("TT14."), let dot = code.lastIndex(of: "."),
          dot >= code.index(code.startIndex, offsetBy: 5) else { return nil }
    let fields = code[code.index(code.startIndex, offsetBy: 5)..<dot].split(separator: ":")
    let token = String(code[code.index(after: dot)...])
    guard fields.count == 3, Self.privateHost(String(fields[0])),
          fields[1] == String(Self.port), Self.hash(String(fields[2])),
          token.utf8.count == 43, token.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
          }) else { return nil }
    host = String(fields[0])
    pin = String(fields[2])
    self.token = token
  }

  static func privateHost(_ host: String) -> Bool {
    let fields = host.split(separator: ".", omittingEmptySubsequences: false)
    let parts = fields.compactMap { UInt8($0) }
    guard fields.count == 4, parts.count == 4,
          zip(parts, fields).allSatisfy({ String($0.0) == $0.1 }) else { return false }
    return parts[0] == 10 || parts[0] == 172 && (16...31).contains(parts[1])
      || parts[0] == 192 && parts[1] == 168
  }

  static func hash(_ string: String) -> Bool {
    string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

struct MetadataManifest: Codable, Equatable, Sendable {
  let version: Int
  let buckets: [String]

  func validate() throws {
    guard version == 1, buckets.count == 64, buckets.allSatisfy(MetadataPair.hash)
    else { throw MetadataError.invalidData }
  }
}

struct MetadataPlaylist: Codable, Sendable {
  let id: String
  let name: String
  let songCount: Int
  let artworkID: String?
  let position: Int
  let trackIDs: [String]

  var playlist: Playlist { Playlist(id: id, name: name, songCount: songCount, artworkID: artworkID) }
}

struct MetadataBucket: Codable, Sendable {
  let tracks: [Track]
  let playlists: [MetadataPlaylist]
}

struct MetadataSnapshot: Sendable {
  let authority: String
  let date: Date
  let tracks: [String: Track]
  let playlists: [MetadataPlaylist]

  func tracks(in id: String) -> [Track]? {
    if id == "navidrome" {
      return tracks.values.sorted {
        $0.title.localizedStandardCompare($1.title) == .orderedAscending
      }
    }
    return playlists.first { $0.id == id }?.trackIDs.compactMap { tracks[$0] }
  }

  func search(_ text: String) -> [Track] {
    Array(tracks.values.filter { track in
      [track.title, track.artist, track.album, track.albumArtist].compactMap { $0 }
        .contains { $0.localizedCaseInsensitiveContains(text) }
    }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.prefix(100))
  }
}

actor MetadataDisk {
  struct Revision: Codable, Sendable {
    let authority: String
    let manifest: MetadataManifest
    let date: Date
  }

  struct Stats: Sendable {
    let artwork: Int
    let bytes: Int
  }

  private let root: URL
  private let fm = FileManager.default
  private let decoder = JSONDecoder()
  private var buckets: URL { root.appendingPathComponent("buckets", isDirectory: true) }
  private var artwork: URL { root.appendingPathComponent("artwork", isDirectory: true) }
  private var revisionFile: URL { root.appendingPathComponent("active.json") }

  init(root: URL) { self.root = root }

  func restore() throws -> MetadataSnapshot? {
    guard let rev = try revision() else { return nil }
    return try load(rev)
  }

  func stage(_ data: Data, hash: String) throws {
    guard MetadataPair.hash(hash), data.count <= 4_500_000 else { throw MetadataError.invalidData }
    _ = try decoder.decode(MetadataBucket.self, from: data)
    try prepare(buckets)
    let file = buckets.appendingPathComponent(hash)
    let bytes = children(buckets).reduce(0) { $0 + size($1) } - size(file)
    guard bytes + data.count <= 48 * 1024 * 1024 else { throw MetadataError.invalidData }
    try data.write(to: file, options: .atomic)
  }

  func bucketData(_ hash: String) -> Data? {
    guard MetadataPair.hash(hash) else { return nil }
    return try? Data(contentsOf: buckets.appendingPathComponent(hash), options: .mappedIfSafe)
  }

  func prepareSync(_ manifest: MetadataManifest) throws {
    try manifest.validate()
    let keep = Set(manifest.buckets + ((try? revision())?.manifest.buckets ?? []))
    for file in children(buckets) where !keep.contains(file.lastPathComponent) {
      try? fm.removeItem(at: file)
    }
  }

  func commit(_ revision: Revision) throws -> MetadataSnapshot {
    let snapshot = try load(revision)
    try prepare(root)
    try JSONEncoder().encode(revision).write(to: revisionFile, options: .atomic)
    try? prepareSync(revision.manifest)
    return snapshot
  }

  private func revision() throws -> Revision? {
    guard fm.fileExists(atPath: revisionFile.path) else { return nil }
    return try decoder.decode(Revision.self, from: Data(contentsOf: revisionFile))
  }

  private func load(_ revision: Revision) throws -> MetadataSnapshot {
    try revision.manifest.validate()
    guard MetadataPair.hash(revision.authority) else { throw MetadataError.invalidData }
    var tracks: [String: Track] = [:]
    var playlists: [String: MetadataPlaylist] = [:]
    for hash in Set(revision.manifest.buckets) {
      let data = try Data(contentsOf: buckets.appendingPathComponent(hash))
      let bucket = try decoder.decode(MetadataBucket.self, from: data)
      for track in bucket.tracks {
        guard track.id.hasPrefix("nav:"), tracks.updateValue(track, forKey: track.id) == nil
        else { throw MetadataError.invalidData }
      }
      for playlist in bucket.playlists {
        guard playlist.id.hasPrefix("navplaylist:"), playlist.songCount == playlist.trackIDs.count,
              playlists.updateValue(playlist, forKey: playlist.id) == nil else { throw MetadataError.invalidData }
      }
      guard tracks.count <= 10_000, playlists.count <= 250 else { throw MetadataError.invalidData }
    }
    guard playlists.values.allSatisfy({ $0.trackIDs.allSatisfy { tracks[$0] != nil } })
    else { throw MetadataError.invalidData }
    return MetadataSnapshot(
      authority: revision.authority, date: revision.date, tracks: tracks,
      playlists: playlists.values.sorted { $0.position < $1.position }
    )
  }

  func image(authority: String, id: String) -> Data? {
    guard let file = artFile(authority, id) else { return nil }
    return try? Data(contentsOf: file)
  }

  func imageAge(authority: String, id: String, now: Date) -> TimeInterval? {
    guard let file = artFile(authority, id) else { return nil }
    return modification(file).map { now.timeIntervalSince($0) }
  }

  func touchImage(authority: String, id: String, now: Date) {
    guard let file = artFile(authority, id) else { return }
    try? fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
  }

  func saveImage(_ data: Data, authority: String, id: String, limit: Int = 64 * 1024 * 1024) throws {
    guard let file = artFile(authority, id), (1...512_000).contains(data.count),
          data.count <= limit else { throw MetadataError.invalidData }
    try prepare(artwork)
    try data.write(to: file, options: .atomic)
    var files = children(artwork)
    var bytes = files.reduce(0) { $0 + size($1) }
    files = files.filter { $0.lastPathComponent != file.lastPathComponent }
      .sorted { (modification($0) ?? .distantPast) < (modification($1) ?? .distantPast) }
    for old in files where bytes > limit {
      let length = size(old)
      if (try? fm.removeItem(at: old)) != nil { bytes -= length }
    }
  }

  func clearArtwork() throws {
    if fm.fileExists(atPath: artwork.path) { try fm.removeItem(at: artwork) }
  }

  func stats() -> Stats {
    let art = children(artwork)
    return Stats(artwork: art.count, bytes: (art + children(buckets) + [revisionFile]).reduce(0) { $0 + size($1) })
  }

  private func artFile(_ authority: String, _ id: String) -> URL? {
    guard MetadataPair.hash(authority), MetadataPair.hash(id) else { return nil }
    return artwork.appendingPathComponent("\(authority)-\(id).jpg")
  }

  private func prepare(_ url: URL) throws {
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    var folder = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
  }

  private func children(_ url: URL) -> [URL] {
    (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
  }

  private func modification(_ file: URL) -> Date? {
    try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
  }

  private func size(_ file: URL) -> Int {
    (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
  }
}
