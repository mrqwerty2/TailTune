import SwiftUI

struct LibraryView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var metadata: MetadataSync

  var body: some View {
    List {
      if !model.searchText.isEmpty {
        Section("Search results") {
          if model.searchResults.isEmpty {
            ContentUnavailableView(
              "No matches", systemImage: "music.note",
              description: Text("Search your Navidrome library."))
          }
          ForEach(model.searchResults) { track in
            TrackRow(track: track, trailingSystemImage: "text.badge.plus") {
              Task { await model.addToQueue(track) }
            }
            .onTapGesture { Task { await model.playTrack(track) } }
          }
        }
      } else {
        Section("Navidrome playlists") {
          if model.visiblePlaylists.isEmpty {
            Text(
              model.ble.connectionState.isReady
                ? "No playlists found." : "Connect to your Samsung to browse playlists."
            )
            .foregroundStyle(.secondary)
          }
          ForEach(model.visiblePlaylists) { playlist in
            NavigationLink {
              PlaylistDetailView(playlist: playlist)
            } label: {
              HStack {
                ArtworkView(id: metadata.playlistArt(playlist), placeholder: "music.note.list")
                  .frame(width: 42, height: 42)
                VStack(alignment: .leading) {
                  Text(playlist.name)
                  if let count = playlist.songCount {
                    Text("\(count) songs").font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
            }
          }
        }
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .navigationTitle("Library")
    .searchable(text: $model.searchText, prompt: "Search songs")
    .onSubmit(of: .search) { Task { await model.search() } }
    .onChange(of: model.searchText) { _, value in
      if value.isEmpty { model.searchResults = [] }
      else if !model.ble.connectionState.isReady { Task { await model.search() } }
    }
    .refreshable { await model.refreshAll() }
  }
}

private struct PlaylistDetailView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var metadata: MetadataSync
  let playlist: Playlist

  var body: some View {
    List {
      Section {
        if let artwork = metadata.playlistArt(playlist) {
          ArtworkView(id: artwork, placeholder: "music.note.list", cornerRadius: 16)
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 240)
            .frame(maxWidth: .infinity)
        }
        Button {
          Task { await model.playPlaylist(playlist) }
        } label: {
          Label("Play playlist", systemImage: "play.fill")
        }
        .disabled(model.visiblePlaylistTracks.isEmpty || !model.ble.connectionState.isReady)
        if model.playlistIsRefreshing {
          HStack(spacing: 8) {
            ProgressView()
            Text("Refreshing playlist…").foregroundStyle(.secondary)
          }
        }
      }
      Section("Songs") {
        ForEach(Array(model.visiblePlaylistTracks.enumerated()), id: \.offset) {
          index, track in
          TrackRow(track: track, trailingSystemImage: "text.badge.plus") {
            Task { await model.addToQueue(track) }
          }
          .onTapGesture { Task { await model.playPlaylist(playlist, index: index) } }
        }
        if model.playlistHasMore {
          Button("Load more songs") { Task { await model.loadMorePlaylist() } }
            .disabled(!model.ble.connectionState.isReady || model.playlistIsRefreshing)
        }
      }
    }
    .navigationTitle(playlist.name)
    .task { await model.loadPlaylist(playlist) }
    .refreshable { await model.loadPlaylist(playlist, forceRefresh: true) }
    .onDisappear { model.closePlaylist(playlist.id) }
  }
}
