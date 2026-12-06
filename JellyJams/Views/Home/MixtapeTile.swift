import SwiftUI

/// A home tile for a Jelly Jams Backend mixtape: a tap starts it playing,
/// matching the Mixtapes screen, rather than opening the playlist. The name is
/// shown without the ending the backend identifies its output by.
struct MixtapeTile: View {
    let mixtape: BaseItemDto

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(PreferencesStore.self) private var preferences

    var body: some View {
        HomeItemTile(item: mixtape, title: preferences.mixtapeName(for: mixtape)) { _ in
            play()
        }
    }

    /// The tracks are fetched on tap, so a row of mixtapes costs nothing until
    /// one of them is played.
    private func play() {
        MixtapePlayback.play(
            mixtape,
            mixtapeName: preferences.mixtapeName(for: mixtape),
            library: session.library,
            surface: playbackRouter.surface,
            playlistStore: playlistStore
        )
    }
}

/// Plays a mixtape: its tracks are resolved on demand, so a row of mixtapes
/// costs nothing until one of them plays, and a failure is reported through
/// the root-hosted action alert. Shared by the mixtape tiles and the pinned-
/// row flow that plays a re-resolved mixtape pin on tap.
@MainActor
enum MixtapePlayback {
    static func play(
        _ mixtape: BaseItemDto,
        mixtapeName: String,
        library: LibraryRepository,
        surface: any PlaybackSurface,
        playlistStore: PlaylistStore
    ) {
        Task {
            do {
                let tracks = try await library.tracks(for: mixtape)
                guard !tracks.isEmpty else {
                    throw JellyfinError.emptyCollection(mixtapeName)
                }
                surface.play(tracks, source: mixtape)
            } catch {
                playlistStore.presentActionError(error.userFacingMessage)
            }
        }
    }
}
