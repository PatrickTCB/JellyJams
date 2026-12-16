import SwiftUI

/// Right-click (macOS) and long-press (iOS / iPadOS / tvOS) actions for a
/// library collection tile — album, artist, playlist or genre.
///
/// The item's songs are resolved lazily, only once an action is chosen, so a
/// grid of hundreds of tiles costs no extra requests.
struct ItemContextMenu: ViewModifier {
    let item: BaseItemDto

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(FavouriteStore.self) private var favourites
    @Environment(DownloadStore.self) private var downloads
    @Environment(PinnedItemsStore.self) private var pinnedItems
    @Environment(\.gridRefreshAction) private var gridRefreshAction
    @Environment(\.offlineBrowsing) private var offlineBrowsing

    @State private var isPresentingNewPlaylist = false
    @State private var isConfirmingDeletePlaylist = false
    #if !os(tvOS)
    @State private var isPresentingShare = false
    #endif
    @State private var newPlaylistName = ""

    private enum CollectionAction {
        case play
        case shuffle
        case playNext
        case addToQueue
        case addToPlaylist(id: String)
        case newPlaylist(name: String)
        case deletePlaylist
    }

    /// Playlists a collection can be added to. A playlist can't be added to
    /// itself.
    private var destinationPlaylists: [BaseItemDto] {
        playlistStore.playlists.filter { $0.id != nil && $0.id != item.id }
    }

    private var isPlaylist: Bool { item.itemType == .playlist }

    func body(content: Content) -> some View {
        content
            .contextMenu { menuItems }
            .onAppear { if !offlineBrowsing && !session.isBrowseOnly { playlistStore.refreshIfNeeded() } }
            .alert("New Playlist", isPresented: $isPresentingNewPlaylist) {
                TextField("Name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) { newPlaylistName = "" }
                Button("Create") {
                    perform(.newPlaylist(name: newPlaylistName))
                    newPlaylistName = ""
                }
            } message: {
                Text("Create a playlist from the songs in “\(item.displayName)”.")
            }
            .alert("Delete Playlist", isPresented: $isConfirmingDeletePlaylist) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) { perform(.deletePlaylist) }
            } message: {
                Text("“\(item.displayName)” will be deleted from the server, along with any downloaded copy. This can’t be undone.")
            }
            #if !os(tvOS)
            .sheet(isPresented: $isPresentingShare) {
                ItemShareDialog(item: item)
            }
            #endif
    }

    // MARK: - Menu

    @ViewBuilder private var playbackAndPlaylistActions: some View {
        Button { perform(.play) } label: { Label("Play", systemImage: "play.fill") }
        Button { perform(.shuffle) } label: { Label("Shuffle", systemImage: "shuffle") }
        Button { perform(.playNext) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { perform(.addToQueue) } label: { Label("Add to Queue", systemImage: "text.append") }
        InstantMixButton(item: item)

        Divider()

        Menu {
            Button {
                newPlaylistName = item.displayName
                presentNewPlaylistPrompt()
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }

            if !destinationPlaylists.isEmpty {
                Divider()
                ForEach(destinationPlaylists) { playlist in
                    Button(playlist.displayName) {
                        if let id = playlist.id { perform(.addToPlaylist(id: id)) }
                    }
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }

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
            Button(role: .destructive) {
                Task {
                    await Self.waitForPresentationDismissal()
                    isConfirmingDeletePlaylist = true
                }
            } label: {
                Label("Delete Playlist", systemImage: "trash")
            }
            .disabled(session.isBrowseOnly)
        }
    }

    // MARK: - Actions

    /// Presentations raised in the same run loop turn as a dismissing context
    /// menu are swallowed, so a prompt opened straight from a menu button
    /// waits for the menu to leave the screen first. Action errors don't need
    /// this — they surface through the root-hosted alert, which no dismissal
    /// can compete with.
    private func presentNewPlaylistPrompt() {
        Task {
            await Self.waitForPresentationDismissal()
            isPresentingNewPlaylist = true
        }
    }

    #if !os(tvOS)
    /// Raised from the context menu, so the dialog waits for the menu to
    /// leave the screen first, for the new playlist prompt's reason.
    private func presentShareDialog() {
        Task {
            await Self.waitForPresentationDismissal()
            isPresentingShare = true
        }
    }
    #endif

    private static func waitForPresentationDismissal() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    private func perform(_ action: CollectionAction) {
        guard let client = session.client else {
            playlistStore.presentActionError(JellyfinError.notAuthenticated.errorDescription)
            return
        }
        if case .newPlaylist(let name) = action,
           name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            playlistStore.presentActionError(JellyfinError.emptyPlaylistName.errorDescription)
            return
        }

        Task {
            do {
                if case .deletePlaylist = action {
                    guard let id = item.id else { throw JellyfinError.missingItemIdentifier }
                    try await playlistStore.deletePlaylist(id: id)
                    if downloads.isDownloaded(item) {
                        downloads.remove(item)
                    }
                    await gridRefreshAction?()
                    return
                }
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
                case .addToPlaylist(let playlistId):
                    try await playlistStore.add(itemIds: tracks.compactMap(\.id),
                                                toPlaylistWithId: playlistId)
                case .newPlaylist(let name):
                    try await playlistStore.createPlaylist(named: name,
                                                           itemIds: tracks.compactMap(\.id))
                case .deletePlaylist:
                    break // handled before track loading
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
