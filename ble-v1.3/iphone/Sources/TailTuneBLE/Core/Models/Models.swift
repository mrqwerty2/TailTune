import Foundation

struct Track: Codable, Identifiable, Hashable, Sendable {
  let id: String
  let title: String
  let artist: String?
  let album: String?
  let durationMs: Int?
  var downloaded: Bool?
  var artworkID: String? = nil
  var albumID: String? = nil
  var artistID: String? = nil
  var albumArtist: String? = nil
  var year: Int? = nil
  var genre: String? = nil
  var trackNumber: Int? = nil
  var discNumber: Int? = nil
}

struct Playlist: Codable, Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let songCount: Int?
  var artworkID: String? = nil
}

struct PlaybackInfo: Codable, Equatable, Sendable {
  let isPlaying: Bool
  let positionMs: Int
  let durationMs: Int
  let volume: Int?
  let shuffle: Bool?
  let repeatMode: String?
  let current: Track?
}

struct DeviceInfo: Codable, Equatable, Sendable {
  enum NetworkAvailability: String, Codable, Sendable {
    case noNetwork = "none"
    case local, validated
  }

  let name: String?
  let appVersion: String?
  let batteryPercent: Int?
  let charging: Bool?
  let batteryStatus: String?
  let navidromeOnline: Bool?
  let networkAvailability: NetworkAvailability?
  let networkWifi: Bool?
  let networkMetered: Bool?
  let metadataHost: String?
  let metadataPort: Int?
  let metadataServerStatus: String?

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    name = try fields.decodeIfPresent(String.self, forKey: .name)
    appVersion = try? fields.decode(String.self, forKey: .appVersion)
    navidromeOnline = try fields.decodeIfPresent(Bool.self, forKey: .navidromeOnline)
    // Invalid optional telemetry must not prevent playback state from decoding.
    batteryPercent = try? fields.decode(Int.self, forKey: .batteryPercent)
    charging = try? fields.decode(Bool.self, forKey: .charging)
    batteryStatus = try? fields.decode(String.self, forKey: .batteryStatus)
    networkAvailability = try? fields.decode(NetworkAvailability.self, forKey: .networkAvailability)
    networkWifi = try? fields.decode(Bool.self, forKey: .networkWifi)
    networkMetered = try? fields.decode(Bool.self, forKey: .networkMetered)
    metadataHost = try? fields.decode(String.self, forKey: .metadataHost)
    metadataPort = try? fields.decode(Int.self, forKey: .metadataPort)
    metadataServerStatus = try? fields.decode(String.self, forKey: .metadataServerStatus)
  }
}

struct Snapshot: Codable, Equatable, Sendable {
  let device: DeviceInfo?
  let playback: PlaybackInfo
  let queueRevision: Int?
  let error: String?
}

struct TrackPage: Codable, Equatable, Sendable {
  let items: [Track]
  let offset: Int
  let total: Int?
  let hasMore: Bool
}

struct PlaylistPage: Codable, Equatable, Sendable {
  let items: [Playlist]
  let offset: Int
  let total: Int?
  let hasMore: Bool
}
