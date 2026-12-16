import SwiftUI
import UIKit

struct ArtworkView: View {
  @EnvironmentObject private var metadata: MetadataSync
  @State private var image: UIImage?
  let id: String?
  var placeholder = "music.note"
  var cornerRadius: CGFloat = 8

  var body: some View {
    RoundedRectangle(cornerRadius: cornerRadius)
      .fill(.quaternary)
      .overlay {
        GeometryReader { geometry in
          if let image {
            Image(uiImage: image)
              .resizable()
              .scaledToFill()
              .frame(width: geometry.size.width, height: geometry.size.height)
          } else {
            Image(systemName: placeholder)
              .font(.system(size: min(72, geometry.size.width * 0.38), weight: .light))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
      .accessibilityHidden(true)
      .task(id: [id ?? "", metadata.snapshot?.authority ?? "", String(metadata.artworkRevision)]) {
        let data: Data?
        if let id { data = await metadata.image(id) } else { data = nil }
        if !Task.isCancelled { image = data.flatMap(UIImage.init(data:)) }
      }
  }
}

struct MiniPlayer: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var metadata: MetadataSync
  let track: Track
  let openPlayer: () -> Void

  var body: some View {
    let details = metadata.details(track)
    let playing = model.snapshot?.playback.isPlaying == true
    HStack(spacing: 14) {
      Button(action: openPlayer) {
        HStack(spacing: 10) {
          ArtworkView(id: details.artworkID).frame(width: 38, height: 38)
          VStack(alignment: .leading) {
            Text(details.title).lineLimit(1).foregroundStyle(.primary)
            Text([details.artist, details.album].compactMap { $0 }.joined(separator: " • "))
              .font(.caption).lineLimit(1).foregroundStyle(.secondary)
          }
          Spacer()
        }
      }
      .buttonStyle(.plain)
      Button {
        Task { await model.control(playing ? "pause" : "play") }
      } label: {
        Image(systemName: playing ? "pause.fill" : "play.fill")
          .frame(width: 32, height: 38)
          .accessibilityLabel(playing ? "Pause" : "Play")
      }
      .disabled(!model.ble.connectionState.isReady)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 6)
    .background(.bar)
  }
}
