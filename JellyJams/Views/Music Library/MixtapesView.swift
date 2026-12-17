import SwiftUI

/// The mixtapes the Jelly Jams Backend builds, listed as things to press play
/// on.
///
/// A tap plays one instead of opening it: these are generated rather than
/// assembled by hand, so listening is what the user wants from them, and the
/// contents are only ever a snapshot of the last generation. The playlist
/// itself is still reachable through the context menu's "View", and every
/// mixtape keeps the usual play, shuffle and queue actions.
///
/// Mixtapes are shown under their own names, without the ending the backend
/// puts on them — see ``mixtapeName(_:)``.
struct MixtapesView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PreferencesStore.self) private var preferences
    @Environment(PlaylistStore.self) private var playlistStore
    let model: PagedItems

    @State private var isComposingTape = false
    @State private var isShowingConfiguredTapes = false

    /// The split that picks the backend's mixtapes out of the library: what
    /// the list fetches with, and what takes the backend's ending back off
    /// the names it shows.
    private var nameFilter: PlaylistNameFilter? {
        preferences.playlistNameFilter(for: model.list)
    }

    private var query: LibraryQuery {
        model.query(nameFilter: nameFilter)
    }

    /// With playback disabled, let the grid navigate to the playlist.
    private var selectionAction: ((BaseItemDto) -> Void)? {
        guard !session.isBrowseOnly else { return nil }
        return play
    }

    var body: some View {
        ItemGrid(
            model: model,
            emptyMessage: "No mixtapes",
            emptySystemImage: "recordingtape.circle.fill",
            onSelect: selectionAction,
            title: mixtapeName
        )
        .navigationTitle(LibrarySection.mixtapes.title)
        // Once I get the UI rewrite done for mixtape management, I
        // need to enable them here. Because of how navigation by tv
        // remote works, these need their own toolbar
        //.tvScrollingBar(title: LibrarySection.mixtapes.title) {
        //    configuredTapesButton
        //    newMixtapeButton
        //}
        .refreshToolbarItem { await model.reload() }
        #if !os(tvOS)
        .toolbar {
            // The backend's own controls, beside the playlists they manage:
            // what tapes are set up (a read), and a new one (a write) —
            // the plus last, as on Playlists, with the tape list to its
            // left.
            // So far, I don't have a good UI idea for making or managing
            // mixtapes on tvOS. Therefore we disable the option for now.
            ToolbarItem {
                configuredTapesButton
            }
            ToolbarItem {
                newMixtapeButton
                    .disabled(session.isBrowseOnly)
            }
        }
        #endif
        .sheet(isPresented: $isComposingTape) { MixtapeComposer() }
        .sheet(isPresented: $isShowingConfiguredTapes) { ConfiguredTapes() }
        .task(id: model.loadKey(query)) { await model.load(query, from: session.library) }
        .refreshable { Task { await model.reload() } }
    }

    private var configuredTapesButton: some View {
        Button { isShowingConfiguredTapes = true } label: {
            Label("Configured Tapes", systemImage: "recordingtape.circle")
        }
    }

    private var newMixtapeButton: some View {
        Button { isComposingTape = true } label: {
            Label("New Mixtape", systemImage: "plus")
        }
        #if !os(tvOS)
        .keyboardShortcut("n", modifiers: .command)
        #endif
    }

    /// A mixtape is called by its own name. The ending that identifies it as
    /// generated is the backend's business, and repeats on every tile of a
    /// section where nothing else exists.
    private func mixtapeName(_ mixtape: BaseItemDto) -> String {
        nameFilter?.trimmingMatchedEnding(from: mixtape.displayName) ?? mixtape.displayName
    }

    /// Starts a mixtape playing, from its first track.
    ///
    /// The tracks are fetched on tap rather than carried by the grid, which
    /// only knows the playlists — so a screen of a hundred mixtapes costs
    /// nothing until one of them is played.
    private func play(_ mixtape: BaseItemDto) {
        Task {
            do {
                let tracks = try await session.library.tracks(for: mixtape)
                guard !tracks.isEmpty else {
                    throw JellyfinError.emptyCollection(mixtapeName(mixtape))
                }
                playbackRouter.surface.play(tracks, source: mixtape)
            } catch {
                // The root-hosted alert, as with the context menu's actions:
                // the failure lands long after the tap that caused it.
                playlistStore.presentActionError(error.userFacingMessage)
            }
        }
    }
}
