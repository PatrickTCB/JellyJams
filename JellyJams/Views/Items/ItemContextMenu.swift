import SwiftUI

/// Right-click (macOS) and long-press (iOS / iPadOS / tvOS) actions for a
/// library collection tile — album, artist, playlist or genre.
///
/// The item's songs are resolved lazily, only once an action is chosen.
struct ItemContextMenu: ViewModifier {
    let item: BaseItemDto

    @Environment(\.offlineBrowsing) private var offlineBrowsing

    func body(content: Content) -> some View {
        ItemActionsMenu(item: item, trigger: .contextMenu) {
            content
                #if !os(tvOS)
                // Drag to the queue or a playlist, ⌘C to copy — as a library item,
                // and as text another app can paste. Genres stand down.
                .libraryItemTransferable(item)
                #endif
                .loadPlaylistAccess(for: offlineBrowsing ? nil : item)
        }
    }
}

/// An ellipsis button that opens the same menu of actions as the item's tile
/// context menu (``View/itemContextMenu(for:)``) — for the detail screens,
/// where there is no tile to long-press. The menu's items and the
/// presentations its actions raise are shared through ``ItemActionsMenu``,
/// so the two entry points always offer exactly the same options.
struct ItemContextMenuButton: View {
    let item: BaseItemDto
    #if os(macOS)
    var size: Font = .title2
    #else
    var size: Font = .body
    #endif

    var body: some View {
        ItemActionsMenu(item: item, trigger: .ellipsisButton) {
            Image(systemName: "ellipsis")
                .font(size)
                .accessibilityLabel("More actions")
        }
        // A menu that behaves as a plain button, so a `buttonStyle` applied
        // by the caller (a bordered one in a header's action row) reaches
        // it — see `menuStyle(_:)`/`buttonStyle(_:)`.
        .menuStyle(.button)
        .help("More actions")
    }
}

/// The shared machinery behind ``ItemContextMenu`` and
/// ``ItemContextMenuButton``: the menu's items, the actions they perform, and
/// the sheets and alerts those actions raise.
///
/// The trigger decides how the menu is presented: `.contextMenu` attaches it
/// to `content` (long-press on iOS / iPadOS / tvOS, right-click on macOS),
/// `.ellipsisButton` presents it from a `Menu` whose label is `content` (the
/// ellipsis icon). The sheets and alerts attach to whatever hosts the menu
/// either way — a menu is itself a presentation, so they cannot be attached
/// inside its content.
private struct ItemActionsMenu<Content: View>: View {
    enum Trigger {
        case contextMenu
        case ellipsisButton
    }

    let item: BaseItemDto
    let trigger: Trigger
    @ViewBuilder let content: () -> Content

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(FavouriteStore.self) private var favourites
    @Environment(DownloadStore.self) private var downloads
    @Environment(PinnedItemsStore.self) private var pinnedItems
    @Environment(\.gridRefreshAction) private var gridRefreshAction
    @Environment(\.offlineBrowsing) private var offlineBrowsing

    @State private var isAddingToPlaylist = false
    @State private var isConfirmingDeletePlaylist = false
    @State private var isEditingPlaylist = false
    @State private var currentVisibility: Bool?
    #if !os(tvOS)
    @State private var isPresentingShare = false
    #endif

    private enum CollectionAction {
        case play
        case shuffle
        case playNext
        case addToQueue
    }

    private var isPlaylist: Bool { item.itemType == .playlist }

    var body: some View {
        menuHost
            .sheet(isPresented: $isAddingToPlaylist) {
                PlaylistSheet(source: .collection(item))
            }
            .alert("Playlist Visibility", isPresented: Binding(
                get: { currentVisibility != nil },
                set: { if !$0 { currentVisibility = nil } }
            ), presenting: currentVisibility) { isPublic in
                Button(isPublic ? "Make Private" : "Make Public") {
                    editPlaylist { id in try await playlistStore.setPublic(!isPublic, id: id) }
                }
                Button("Cancel", role: .cancel) { }
            } message: { isPublic in
                Text(isPublic
                    ? "“\(item.displayName)” is public. Making it private keeps any individual shares."
                    : "“\(item.displayName)” is private. Anyone on this Jellyfin server can view a public playlist.")
            }
            .alert("Delete Playlist", isPresented: $isConfirmingDeletePlaylist) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    editPlaylist { id in
                        try await playlistStore.deletePlaylist(id: id)
                        if downloads.isDownloaded(item) { downloads.remove(item) }
                        await gridRefreshAction?()
                    }
                }
            } message: {
                Text("“\(item.displayName)” will be deleted from the server, along with any downloaded copy. This can’t be undone.")
            }
            #if !os(tvOS)
            .sheet(isPresented: $isPresentingShare) {
                ItemShareDialog(item: item)
            }
            #endif
    }

    /// The menu, presented the way the trigger asks for: a context menu on
    /// `content`, or a `Menu` whose label is `content`.
    @ViewBuilder private var menuHost: some View {
        switch trigger {
        case .contextMenu:
            content().contextMenu { menuItems }
        case .ellipsisButton:
            Menu { menuItems } label: { content() }
        }
    }

    // MARK: - Menu

    @ViewBuilder private var playbackAndPlaylistActions: some View {
        Button { perform(.play) } label: { Label("Play", systemImage: "play.fill") }
        Button { perform(.shuffle) } label: { Label("Shuffle", systemImage: "shuffle") }
        Button { perform(.playNext) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { perform(.addToQueue) } label: { Label("Add to Queue", systemImage: "text.append") }
        InstantMixButton(item: item)

        Divider()

        #if !os(tvOS)
        // Genres have no transfer, so no Copy for them.
        if let transfer = LibraryItemTransfer(item: item) {
            Button { LibraryItemTransfer.copyToPasteboard([transfer]) } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
        #endif

        AddToPlaylistButton { isAddingToPlaylist = true }

        // Bans only appear for items that can be banned (albums and artists —
        // not playlists or genres), and only while the backend can take them.
        BanMenu(item: item)
    }

    @ViewBuilder private var menuItems: some View {
        if !session.isBrowseOnly { playbackAndPlaylistActions }

        // The artist page loads from the server, so browsing downloads
        // doesn't offer it — the rule Instant Mix follows.
        if item.itemType == .musicAlbum, !offlineBrowsing, let artist = item.artistNavigationItem {
            Divider()
            Button { navigator.open(artist) } label: {
                Label("View Artist", systemImage: "person")
            }
        }

        Divider()

        if !session.isBrowseOnly {
            Button { favourites.toggle(item) } label: {
                Label(
                    favourites.isFavourite(item) ? "Remove from Favourites" : "Add to Favourites",
                    systemImage: favourites.isFavourite(item) ? "heart.slash" : "heart"
                )
            }
            .disabled(favourites.isBusy(item))
        }

        if let pinKind = pinnedItems.kind(for: item) {
            if pinnedItems.contains(item) {
                Button { pinnedItems.unpin(item) } label: {
                    Label("Unpin from Home", systemImage: "pin.slash")
                }
            } else {
                // The limit is stated in the label because a disabled menu
                // item cannot explain itself otherwise.
                Button { pinnedItems.pin(item, kind: pinKind) } label: {
                    Label(
                        pinnedItems.isFull
                            ? "Pin to Home (\(PinnedItemsStore.maxPins) max)"
                            : "Pin to Home",
                        systemImage: "pin"
                    )
                }
                .disabled(pinnedItems.isFull)
            }
        }

        #if !os(tvOS)
        // No system share sheet on tvOS, so no Share there.
        Divider()
        Button { presentShareDialog() } label: {
            Label("Share…", systemImage: "square.and.arrow.up")
        }
        .disabled(item.id == nil || session.currentUser == nil)

        // No download actions on tvOS: the system can purge anything
        // downloaded without warning, so the feature is hidden there.
        if session.canDownload {
            Divider()
            Button {
                if downloads.isDownloaded(item) {
                    downloads.remove(item)
                } else {
                    downloads.download(item)
                }
            } label: {
                Label(
                    downloads.isDownloaded(item) ? "Remove Download" : "Download",
                    systemImage: downloads.isDownloaded(item) ? "arrow.down.circle.fill" : "arrow.down.circle"
                )
            }
            .disabled(downloads.isBusy(item))
        }
        #endif

        if isPlaylist {
            Divider()
            // Opening a playlist's contents. Mixtapes play on a tap
            // instead, so this is their only way in; ordinary playlists get it
            // too, so the action lives in one place whatever the list.
            Button { navigator.open(item) } label: {
                Label("View", systemImage: "music.note.list")
            }
            if !session.isBrowseOnly, !offlineBrowsing, playlistStore.editAccess(for: item) == .editable {
                Button {
                    // GET /Playlists/{id} includes every song id, so ask for
                    // OpenAccess only when the user wants to change it.
                    editPlaylist { id in
                        async let visibility = playlistStore.isPublic(id: id)
                        await Self.waitForPresentationDismissal()
                        currentVisibility = try await visibility
                    }
                } label: {
                    Label("Playlist Visibility…", systemImage: "eye")
                }
                .disabled(isEditingPlaylist)
                if item.canDelete == true {
                    Button(role: .destructive) {
                        Task {
                            await Self.waitForPresentationDismissal()
                            isConfirmingDeletePlaylist = true
                        }
                    } label: {
                        Label("Delete Playlist", systemImage: "trash")
                    }
                    .disabled(isEditingPlaylist)
                }
            }
        }
    }

    // MARK: - Actions

    private func editPlaylist(_ action: @escaping (String) async throws -> Void) {
        guard let id = item.id, !isEditingPlaylist else { return }
        isEditingPlaylist = true
        Task {
            defer { isEditingPlaylist = false }
            do {
                try await action(id)
            } catch where !error.isCancellation {
                playlistStore.presentActionError(error.userFacingMessage)
            } catch {}
        }
    }

    #if !os(tvOS)
    private func presentShareDialog() {
        Task {
            await Self.waitForPresentationDismissal()
            isPresentingShare = true
        }
    }
    #endif

    /// Presentations raised in the same turn as a dismissing menu are swallowed.
    private static func waitForPresentationDismissal() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    private func perform(_ action: CollectionAction) {
        guard let client = session.client else {
            playlistStore.presentActionError(JellyfinError.notAuthenticated.errorDescription)
            return
        }
        Task {
            do {
                let tracks = try await client.tracks(for: item)
                guard !tracks.isEmpty else {
                    throw JellyfinError.emptyCollection(item.displayName)
                }
                switch action {
                case .play:
                    playbackRouter.surface.play(tracks, source: item)
                case .shuffle:
                    playbackRouter.surface.play(tracks, shuffled: true, source: item)
                case .playNext:
                    playbackRouter.surface.playNext(tracks)
                case .addToQueue:
                    playbackRouter.surface.addToQueue(tracks)
                }
            } catch {
                playlistStore.presentActionError(error.userFacingMessage)
            }
        }
    }
}

extension View {
    /// Adds the shared library item actions as a context menu (right-click on
    /// macOS, long-press on iOS, iPadOS and tvOS).
    ///
    /// Apply this to the `Button` / `NavigationLink` itself, never to its
    /// label: on tvOS a menu attached inside the label leaves the button
    /// unaware of the long press, so releasing the press fires the button's
    /// action as well as opening the menu. Outside, the long press belongs to
    /// the menu alone — the arrangement ``TrackRow`` uses for songs.
    func itemContextMenu(for item: BaseItemDto) -> some View {
        modifier(ItemContextMenu(item: item))
    }
}
