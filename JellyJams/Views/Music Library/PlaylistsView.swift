import SwiftUI

struct PlaylistsView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PreferencesStore.self) private var preferences
    let model: PagedItems

    /// The playlists the user made. While the app is registered with a
    /// backend, the mixtapes it builds belong to that section instead and are
    /// left out of this list.
    private var query: LibraryQuery {
        model.query(nameFilter: preferences.playlistNameFilter(for: model.list))
    }

    var body: some View {
        ItemGrid(model: model, emptyMessage: "No playlists", emptySystemImage: "music.note.list")
            .navigationTitle("Playlists")
            .tvScrollingBar(title: "Playlists")
            .newPlaylistToolbarItem { await model.reload() }
            .refreshToolbarItem { await model.reload() }
            .task(id: model.loadKey(query)) { await model.load(query, from: session.library) }
            .refreshable { Task {await model.reload() }}
    }
}
