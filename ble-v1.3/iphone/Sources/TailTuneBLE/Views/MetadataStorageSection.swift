import SwiftUI

struct MetadataStorageSection: View {
  @EnvironmentObject private var metadata: MetadataSync
  @EnvironmentObject private var model: AppModel
  @State private var code = ""
  @State private var pairing = false
  @State private var clearing = false

  private var availability: String {
    if !metadata.paired { return "Pair Samsung" }
    if !metadata.hasWiFi { return "Wi-Fi unavailable" }
    if metadata.reachable { return "Samsung reachable" }
    return "Reachability unverified"
  }

  var body: some View {
    Section("Metadata & Storage") {
      LabeledContent("Wi-Fi synchronization", value: availability)
      Toggle("Automatic Wi-Fi metadata sync", isOn: Binding(
        get: { metadata.automatic }, set: metadata.setAutomatic))
      Button("Sync Metadata Now") { metadata.syncNow() }
        .disabled(!metadata.paired || metadata.progress != nil)
      if let progress = metadata.progress {
        HStack {
          ProgressView()
          Text(progress).foregroundStyle(.secondary)
        }
      }
      LabeledContent("Last successful sync") {
        if let date = metadata.snapshot?.date {
          Text(date.formatted(date: .abbreviated, time: .shortened))
        } else {
          Text("Never")
        }
      }
      LabeledContent("Cached tracks", value: (metadata.snapshot?.tracks.count ?? model.legacyCachedTrackCount).formatted())
      LabeledContent("Cached artwork", value: metadata.artworkCount.formatted())
      LabeledContent("Cache storage", value: ByteCountFormatter.string(
        fromByteCount: Int64(metadata.cacheBytes), countStyle: .file))
      Button("Clear artwork cache", role: .destructive) { clearing = true }
        .disabled(metadata.artworkCount == 0 || metadata.progress != nil)
      Button(metadata.paired ? "Replace Wi-Fi pairing" : "Pair Samsung for Wi-Fi") { pairing = true }
        .disabled(metadata.progress != nil)
      if metadata.paired {
        Button("Forget Wi-Fi pairing", role: .destructive) { metadata.forgetPairing() }
          .disabled(metadata.progress != nil)
      }
      if let notice = metadata.notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
    }
    .alert("Pair Samsung for Wi-Fi", isPresented: $pairing) {
      SecureField("TailTune pairing code", text: $code).textInputAutocapitalization(.never)
      Button("Pair") { metadata.pairWithCode(code); code = "" }
      Button("Cancel", role: .cancel) { code = "" }
    } message: {
      Text("Copy the private pairing code from TailTune on Samsung.")
    }
    .confirmationDialog("Clear cached artwork on this iPhone?", isPresented: $clearing) {
      Button("Clear artwork", role: .destructive) { Task { await metadata.clearArtwork() } }
    }
  }
}
