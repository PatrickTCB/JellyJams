import SwiftUI

/// Toolbar actions for the tracks selected in a list — Play Next, Add to
/// Queue, Add to Playlist — applied to every selected track at once, in list
/// order. The hosting screen shows it only while something is selected, the
/// same condition-under-which pattern as playlist detail's "Remove N".
///
/// Only the three actions that make sense for any track list live here;
/// selection-specific ones (removing playlist entries) stay with the screen
/// that owns them.
struct TrackSelectionMenu: View {
    /// The selected tracks in list order.
    let tracks: [BaseItemDto]

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @State private var isAddingToPlaylist = false

    var body: some View {
        Menu {
            Button { playbackRouter.surface.playNext(tracks) } label: { Label("Play Next", systemImage: "text.insert") }
            Button { playbackRouter.surface.addToQueue(tracks) } label: { Label("Add to Queue", systemImage: "text.append") }

            AddToPlaylistButton(isPresented: $isAddingToPlaylist)
        } label: {
            Label("\(tracks.count) Selected", systemImage: "checkmark.circle")
        }
        .disabled(session.isBrowseOnly)
        .sheet(isPresented: $isAddingToPlaylist) {
            PlaylistSheet(source: .tracks(tracks))
        }
    }
}
