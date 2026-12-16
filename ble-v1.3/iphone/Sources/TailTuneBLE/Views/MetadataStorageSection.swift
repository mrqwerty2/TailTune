import SwiftUI
import UIKit

struct MetadataStorageSection: View {
  @EnvironmentObject private var metadata: MetadataSync
  @EnvironmentObject private var model: AppModel
  @Environment(\.openURL) private var openURL
  let pinFocused: FocusState<Bool>.Binding
  @Binding var pinFrame: CGRect
  @State private var pin = ""
  @State private var clearing = false
  @State private var showDiagnostics = false

  private var pairingUnavailable: String? {
    metadata.pairingState.unavailableReason(pin: pin, bluetooth: model.ble.metadataPairingAvailability)
  }

  var body: some View {
    Section("Metadata & Storage") {
      LabeledContent("Wi-Fi synchronization", value: metadata.reachability.title)
      Toggle("Automatic Wi-Fi metadata sync", isOn: Binding(
        get: { metadata.automatic }, set: metadata.setAutomatic))
      Button("Retry Connection") { metadata.retryConnection() }
      DisclosureGroup("Wi-Fi Diagnostics", isExpanded: $showDiagnostics) {
        LabeledContent("Metadata server", value: metadata.serverStatus)
        LabeledContent("Samsung endpoint", value: metadata.diagnosticAddress ?? "Unknown")
        LabeledContent("Endpoint discovery", value: metadata.discoveryStatus)
        LabeledContent("Last reachability error", value: metadata.lastReachabilityError ?? "None")
        LabeledContent("Last pairing error", value: metadata.lastPairingError ?? "None")
        LabeledContent("Authentication", value: metadata.authenticationStatus)
      }
      if metadata.reachability == .permissionDenied,
         let settings = URL(string: UIApplication.openSettingsURLString) {
        Button("Open iPhone Settings") { openURL(settings) }
      }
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
      if metadata.pairingState.showsForm(hasCredential: metadata.paired) {
        SecureField("Samsung pairing PIN", text: $pin)
          .keyboardType(.asciiCapableNumberPad)
          .focused(pinFocused)
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pinFrame = $0 }
        Button("Pair") {
          pinFocused.wrappedValue = false
          metadata.pair(with: pin, via: model.ble)
          pin = ""
        }
        .disabled(pairingUnavailable != nil)
        if let pairingUnavailable {
          Text(pairingUnavailable).font(.footnote).foregroundStyle(.secondary)
        }
      } else {
        Button("Pair again") { metadata.requestPairingReplacement() }
          .disabled(metadata.pairingState.isPairing)
      }
      if metadata.paired {
        Button("Forget Wi-Fi pairing", role: .destructive) { metadata.forgetPairing() }
          .disabled(metadata.progress != nil)
      }
      if let notice = metadata.notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
    }
    .confirmationDialog("Clear cached artwork on this iPhone?", isPresented: $clearing) {
      Button("Clear artwork", role: .destructive) { Task { await metadata.clearArtwork() } }
    }
  }
}
