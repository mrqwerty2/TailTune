import SwiftUI

struct RootView: View {
  @EnvironmentObject private var model: AppModel
  @State private var tab = 0

  var body: some View {
    TabView(selection: $tab) {
      NavigationStack { PlayerView() }
        .tabItem { Label("Now Playing", systemImage: "play.circle.fill") }.tag(0)

      NavigationStack { LibraryView() }
        .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
        .tabItem { Label("Library", systemImage: "music.note.list") }.tag(1)

      NavigationStack { QueueView() }
        .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
        .tabItem { Label("Queue", systemImage: "text.line.first.and.arrowtriangle.forward") }.tag(2)

      NavigationStack { ConnectionView() }
        .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
        .tabItem { Label("Connect", systemImage: "antenna.radiowaves.left.and.right") }.tag(3)
    }
    .overlay(alignment: .top) {
      if !model.ble.connectionState.isReady {
        ConnectionBanner(text: model.ble.connectionState.title)
          .padding(.top, 4)
      }
    }
  }

  @ViewBuilder
  private var miniPlayer: some View {
    if let track = model.presentationTrack {
      MiniPlayer(track: track) { tab = 0 }
    }
  }
}
