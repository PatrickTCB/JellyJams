import SwiftUI

/// Toolbar button that shuffles a paged song list (Songs or Favourite Songs)
/// by asking the server for a random sample rather than only shuffling the
/// pages loaded on screen.
struct ShuffleSongsButton: View {
    let list: LibraryList
    var isDisabled = false

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlaylistStore.self) private var playlistStore

    @State private var isLoading = false

    var body: some View {
        Button(action: shuffle) {
            Label("Shuffle", systemImage: "shuffle")
        }
        .disabled(isDisabled || isLoading || session.isBrowseOnly)
    }

    private func shuffle() {
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                let songs = try await session.library.shuffleSample(for: list)
                guard !songs.isEmpty else { return }
                playbackRouter.surface.play(songs, shuffled: true)
            } catch where !error.isCancellation {
                playlistStore.presentActionError(error.userFacingMessage)
            } catch {}
        }
    }
}
