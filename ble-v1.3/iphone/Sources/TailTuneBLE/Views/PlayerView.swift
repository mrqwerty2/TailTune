import SwiftUI

struct PlayerView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var metadata: MetadataSync
  @State private var dragPosition: Double?
  @State private var volume: Double = 70

  private var track: Track? { model.presentationTrack.map { metadata.details($0) } }

  private var playback: PlaybackInfo? { model.snapshot?.playback }

  var body: some View {
    ScrollView {
      VStack(spacing: 24) {
        ArtworkView(id: track?.artworkID, cornerRadius: 28)
          .aspectRatio(1, contentMode: .fit)
          .padding(.top, 12)

        VStack(spacing: 5) {
          Text(track?.title ?? "Nothing playing")
            .font(.title2.bold())
            .lineLimit(2)
            .multilineTextAlignment(.center)
          Text(track?.artist ?? "TailTune")
            .foregroundStyle(.secondary)
          if let track {
            let release = [track.album, track.year.map(String.init)].compactMap { $0 }
            if !release.isEmpty {
              Text(release.joined(separator: " • ")).font(.subheadline).foregroundStyle(.secondary)
            }
            let details = [
              track.discNumber.map { "Disc \($0)" },
              track.trackNumber.map { "Track \($0)" },
              track.genre
            ].compactMap { $0 }
            if !details.isEmpty {
              Text(details.joined(separator: " • ")).font(.caption).foregroundStyle(.secondary)
            }
          }
          if track != nil && !model.ble.connectionState.isReady {
            Text("Last played").font(.caption).foregroundStyle(.secondary)
          }
        }

        VStack(spacing: 6) {
          Slider(
            value: Binding(
              get: { dragPosition ?? Double(model.displayedPositionMs) },
              set: { dragPosition = $0 }
            ),
            in: 0...Double(max(playback?.durationMs ?? 1, 1)),
            onEditingChanged: { editing in
              if !editing, let value = dragPosition {
                dragPosition = nil
                Task { await model.seek(to: Int(value)) }
              }
            }
          )
          HStack {
            Text(formatTime(Int(dragPosition ?? Double(model.displayedPositionMs))))
            Spacer()
            Text(formatTime(playback?.durationMs ?? 0))
          }
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        }

        HStack(spacing: 34) {
          Button {
            Task { await model.control("previous") }
          } label: {
            Image(systemName: "backward.fill").font(.title2)
          }
          Button {
            Task { await model.control(playback?.isPlaying == true ? "pause" : "play") }
          } label: {
            Image(
              systemName: playback?.isPlaying == true ? "pause.circle.fill" : "play.circle.fill"
            )
            .font(.system(size: 66))
          }
          Button {
            Task { await model.control("next") }
          } label: {
            Image(systemName: "forward.fill").font(.title2)
          }
        }
        .buttonStyle(.plain)
        .disabled(!model.ble.connectionState.isReady)

        HStack(spacing: 12) {
          Image(systemName: "speaker.fill")
          Slider(
            value: $volume, in: 0...100, step: 1,
            onEditingChanged: { editing in
              if !editing { Task { await model.setVolume(Int(volume)) } }
            })
          Image(systemName: "speaker.wave.3.fill")
        }
        .onAppear { volume = Double(playback?.volume ?? 70) }
        .onChange(of: playback?.volume) { _, newValue in
          if let newValue { volume = Double(newValue) }
        }

        if let device = model.snapshot?.device {
          HStack {
            Label(
              device.navidromeOnline == false ? "Offline library" : "Library online",
              systemImage: device.navidromeOnline == false ? "icloud.slash" : "icloud")
            Spacer()
            SamsungBatteryView(showsChargingStatus: false)
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
      .padding()
    }
    .navigationTitle("Now Playing")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Task { await model.refreshAll() }
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .disabled(!model.ble.connectionState.isReady || model.isBusy)
      }
    }
  }

  private func formatTime(_ milliseconds: Int) -> String {
    let seconds = max(milliseconds, 0) / 1000
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}
