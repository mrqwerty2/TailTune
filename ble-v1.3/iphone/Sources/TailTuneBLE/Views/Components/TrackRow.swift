import SwiftUI

struct TrackRow: View {
  @EnvironmentObject private var metadata: MetadataSync
  let track: Track
  var trailingSystemImage: String? = nil
  var action: (() -> Void)? = nil

  var body: some View {
    let details = metadata.details(track)
    HStack(spacing: 12) {
      ArtworkView(id: details.artworkID)
        .frame(width: 44, height: 44)

      VStack(alignment: .leading, spacing: 3) {
        Text(details.title)
          .font(.body.weight(.medium))
          .lineLimit(1)
        Text([details.artist, details.album].compactMap { $0 }.joined(separator: " • "))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 8)
      if track.downloaded == true {
        Image(systemName: "arrow.down.circle.fill")
          .foregroundStyle(.secondary)
          .accessibilityLabel("Downloaded")
      }
      if let trailingSystemImage, let action {
        Button(action: action) { Image(systemName: trailingSystemImage) }
          .buttonStyle(.borderless)
      }
    }
    .contentShape(Rectangle())
  }
}
