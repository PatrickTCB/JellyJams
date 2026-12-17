import SwiftUI

/// Opens the playlist form with no seed songs, then reloads the visible list.
private struct NewPlaylistModifier: ViewModifier {
    @Environment(SessionStore.self) private var session

    let onCreated: () async -> Void

    @State private var isPresenting = false

    func body(content: Content) -> some View {
        let toolbared = content.toolbar {
            ToolbarItem {
                newPlaylistButton
            }
        }
        #if os(tvOS)
        // tvOS browsing screens hide the system bar; their scrolling bar
        // renders the button from here. The sheet stays attached either way.
        let placed = toolbared.environment(\.tvBarNewPlaylist, AnyView(newPlaylistButton))
        #else
        let placed = toolbared
        #endif
        return placed.sheet(isPresented: $isPresenting) {
            PlaylistSheet(source: .empty, onCreated: onCreated)
        }
    }

    private var newPlaylistButton: some View {
        Button {
            isPresenting = true
        } label: {
            Label("New Playlist", systemImage: "plus")
        }
        .disabled(session.isBrowseOnly)
        #if !os(tvOS)
        .keyboardShortcut("n", modifiers: .command)
        #endif
    }
}

extension View {
    /// Adds a New Playlist toolbar button (⌘N on macOS and iOS/iPadOS; also
    /// surfaced in tvOS's scrolling bar) that creates an empty playlist.
    func newPlaylistToolbarItem(onCreated: @escaping () async -> Void) -> some View {
        modifier(NewPlaylistModifier(onCreated: onCreated))
    }
}
