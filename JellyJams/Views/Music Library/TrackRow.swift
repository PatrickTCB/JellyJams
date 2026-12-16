import SwiftUI

/// A single track row used in the album and playlist details, the songs,
/// favourites and downloads lists, search results, and an artist's featured
/// songs. The row follows the standard music-list model everywhere: a single
/// tap or click belongs to the enclosing list's selection, and playback is a
/// deliberate second gesture — a double-click on macOS, a tap outside edit
/// mode on iOS. Lists that keep whole-row tap-to-play (search results, whose
/// List is a navigation list and binds no selection) set ``tapBehavior`` to
/// `.play`. Secondary actions live in the context menu and (on iOS) swipe
/// actions.
struct TrackRow: View {
    let track: BaseItemDto
    var showArtwork = false
    /// How the row answers a tap; see ``TapBehavior``.
    var tapBehavior: TapBehavior = .select
    /// The enclosing list's selected tracks, in list order. When this row is
    /// one of them, the context menu's actions apply to the whole selection —
    /// the standard multi-selection behaviour: acting on one acts on all —
    /// otherwise they apply to this row alone. Lists that bind no selection
    /// (search) leave it empty.
    var selectedTracks: [BaseItemDto] = []
    /// Set by playlist detail views to expose "Remove from Playlist" in the
    /// context menu and (on iOS) trailing swipe actions.
    var onRemoveFromPlaylist: (() -> Void)?
    /// The remote's wrap-to-top action, attached to the row's play button
    /// while this is the hosting page's bottom-most row; nil leaves it plain.
    var onWrapDown: (() -> Void)?
    var onPlay: () -> Void

    /// How the row answers a tap. `.select` (the default) gives the single
    /// tap to the enclosing list's selection, with playback on a deliberate
    /// second gesture: a double-click on macOS, and on iOS a tap while the
    /// list is NOT in edit mode (in edit mode the tap toggles the row's
    /// checkmark, so the label must not compete with it as a button).
    /// `.play` makes the whole row a plain button that starts playback, for
    /// lists that bind no selection of their own.
    enum TapBehavior {
        /// The single tap belongs to the enclosing list's selection.
        case select
        /// The whole row is a plain button that starts playback.
        case play
    }

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(FavouriteStore.self) private var favourites
    @Environment(DownloadStore.self) private var downloads
    /// Inside the Downloads section the row must issue no requests at all: no
    /// artwork fetch, and no background playlist-cache refresh on appear.
    @Environment(\.offlineBrowsing) private var offlineBrowsing

    @State private var isPresentingNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var isPresentingLyrics = false
    #if !os(tvOS)
    @State private var isPresentingShare = false
    #endif
    
    /// Downloaded artwork comes from disk and is never re-requested; see
    /// ``ArtworkImage`` and ``DownloadStore/localArtworkURL(for:)``.
    private var localArtworkURL: URL? { downloads.localArtworkURL(for: track) }

    #if os(iOS)
    /// Active while an enclosing list is in edit mode — playlist detail's
    /// selection mode. The row then stops playing on tap so the list can
    /// select it instead. macOS has no edit mode: a click and modifier-clicks
    /// select there, and a double-click plays.
    @Environment(\.editMode) private var editMode
    #endif

    /// The current track on whichever device is being listened to — the
    /// monitored one while handover controls it, else this device's own.
    private var isCurrent: Bool { playbackRouter.surface.currentItem?.id == track.id }
    private var isFavourite: Bool { favourites.isFavourite(track) }
    #if !os(tvOS)
    private var isDownloaded: Bool { downloads.isDownloaded(track) }
    #endif

    var body: some View {
        playTarget
            .contextMenu { contextMenu }
            .onAppear { if !offlineBrowsing && !session.isBrowseOnly { playlistStore.refreshIfNeeded() } }
            .alert("New Playlist", isPresented: $isPresentingNewPlaylist) {
                TextField("Name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) { newPlaylistName = "" }
                Button("Create") {
                    perform(.newPlaylist(name: newPlaylistName))
                    newPlaylistName = ""
                }
            } message: {
                Text(newPlaylistMessage)
            }
            .sheet(isPresented: $isPresentingLyrics) { LyricsView(track: track) }
            #if !os(tvOS)
            .sheet(isPresented: $isPresentingShare) { ItemShareDialog(item: track) }
            #endif
            #if os(iOS)
            .swipeActions(edge: .leading) {
                if !session.isBrowseOnly {
                    Button {
                        favourites.toggle(track)
                    } label: {
                        Label(isFavourite ? "Unfavourite" : "Favourite", systemImage: isFavourite ? "heart.slash" : "heart")
                    }
                    .tint(.red)
                }
            }
            .swipeActions(edge: .trailing) {
                if !session.isBrowseOnly {
                    Button { playbackRouter.surface.playNext([track]) } label: { Label("Play Next", systemImage: "text.insert") }
                        .tint(.accentColor)
                    if let onRemoveFromPlaylist {
                        Button(role: .destructive, action: onRemoveFromPlaylist) {
                            Label("Remove from Playlist", systemImage: "minus.circle")
                        }
                    } else {
                        Button { playbackRouter.surface.addToQueue([track]) } label: { Label("Queue", systemImage: "text.append") }
                    }
                }
            }
            #endif
    }

    /// The row's tap behaviour. `.play` lists wrap the whole row in a plain
    /// button: tap or click anywhere to play. `.select` lists own the single
    /// tap — list selection on album/playlist details, Songs, Favourites, and
    /// Downloads — so the row is bare and playback happens on a deliberate
    /// second gesture: a double-click on macOS, and on iOS a tap while the
    /// list is NOT in edit mode (in edit mode the tap toggles the row's
    /// checkmark, so the label must not compete with it as a button).
    @ViewBuilder private var playTarget: some View {
        if session.isBrowseOnly {
            rowLabel
                #if os(tvOS)
                .focusable()
                #endif
        } else {
            interactiveRow
        }
    }

    @ViewBuilder private var interactiveRow: some View {
        switch tapBehavior {
        case .play:
            playButton
        case .select:
            #if os(iOS)
            if editMode?.wrappedValue == .active {
                rowLabel
            } else {
                playButton
            }
            #else
            rowLabel
                .onTapGesture(count: 2, perform: onPlay)
            #endif
        }
    }

    private var playButton: some View {
        Button(action: onPlay) { rowLabel }
            .buttonStyle(.plain)
            .remoteFocusWrapItem(onWrapDown)
    }

    private var rowLabel: some View {
        HStack(spacing: 12) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(track.displayName)
                    .lineLimit(1)
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                if let artist = track.subtitleArtist {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if isFavourite {
                Image(systemName: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            #if !os(tvOS)
            // No download badges on tvOS: the system can purge anything
            // downloaded without warning, so the feature is hidden there.
            if session.canDownload && downloads.isBusy(track) {
                ProgressView()
                    .controlSize(.small)
            } else if session.canDownload && isDownloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            #endif
            Text(Format.duration(track.runtimeSeconds))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var leading: some View {
        if showArtwork {
            ArtworkImage(
                url: offlineBrowsing ? nil : session.library.artworkURL(for: track, size: 96),
                localURL: localArtworkURL
            )
                .frame(width: 40, height: 40)
        } else if isCurrent {
            numberColumn {
                Image(systemName: playbackRouter.surface.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        } else {
            numberColumn {
                Text(track.indexNumber.map(String.init) ?? "–")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The number column's width, shared by the track number and the
    /// now-playing icon so a track becoming current doesn't shift the row's
    /// title. Other platforms keep the 24pt column they always had; tvOS's
    /// larger callout stacks a two-digit number in that width, so there the
    /// column is measured against "000" — three digits, room for the 999th
    /// track — in the number's own font, which keeps it right at any text
    /// size. The hidden sizer lays out but never draws; the number centred
    /// over it is what shows.
    private func numberColumn<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        #if os(tvOS)
        Text("000")
            .font(.callout.monospacedDigit())
            .hidden()
            .overlay { content().lineLimit(1) }
        #else
        content()
            .frame(width: 24, alignment: .center)
        #endif
    }

    private enum TrackAction {
        case addToPlaylist(id: String)
        case newPlaylist(name: String)
    }

    private var destinationPlaylists: [BaseItemDto] {
        playlistStore.playlists.filter { $0.id != nil }
    }

    /// The tracks the context menu acts on: the whole selection when this row
    /// is part of it — acting on one selected row acts on all, the standard
    /// multi-selection behaviour — otherwise this row alone. Compared by
    /// playlist entry key so the same song twice in a playlist stays two
    /// distinct rows.
    private var contextTracks: [BaseItemDto] {
        guard selectedTracks.contains(where: { $0.playlistEntryKey == track.playlistEntryKey }) else {
            return [track]
        }
        return selectedTracks
    }

    /// Whether every track the menu acts on is favourited — the menu then
    /// removes the favourite from all; otherwise it adds the missing ones.
    private var allFavourite: Bool { contextTracks.allSatisfy(favourites.isFavourite) }
    #if !os(tvOS)
    private var allDownloaded: Bool { contextTracks.allSatisfy(downloads.isDownloaded) }
    #endif

    @ViewBuilder private var playbackAndPlaylistActions: some View {
        Button { onPlay() } label: { Label("Play", systemImage: "play.fill") }
        Button { playbackRouter.surface.playNext(contextTracks) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { playbackRouter.surface.addToQueue(contextTracks) } label: { Label("Add to Queue", systemImage: "text.append") }
        // Seeded by one song, so it isn't offered for a multi-row selection.
        if contextTracks.count == 1 {
            InstantMixButton(item: track)
        }

        Menu {
            Button {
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

        // The song option covers the selection the row belongs to; the
        // album and artist options stay the row's own, as its navigation
        // buttons do.
        BanMenu(item: track, selectedSongIds: contextTracks.compactMap(\.id))

        if let onRemoveFromPlaylist {
            Button(role: .destructive, action: onRemoveFromPlaylist) {
                Label("Remove from Playlist", systemImage: "minus.circle")
            }
        }
    }

    @ViewBuilder private var contextMenu: some View {
        if !session.isBrowseOnly { playbackAndPlaylistActions }

        // The artist and album pages load from the server, as do the
        // lyrics, so browsing downloads doesn't offer them — the rule
        // Instant Mix follows. They always mean the row's own song, whatever
        // the selection. Lyrics stay in the menu for a song the server has
        // none for, disabled, like the now playing screen's lyrics button.
        if !offlineBrowsing {
            Divider()
            ForEach(track.artistNavigationItems) { artist in
                Button { navigator.open(artist) } label: {
                    Label(artist.displayName, systemImage: "person")
                }
            }
            if let album = track.albumNavigationItem {
                Button { navigator.open(album) } label: {
                    Label(album.displayName, systemImage: "record.circle.fill")
                }
            }
            Button { presentLyrics() } label: {
                Label("View Lyrics", systemImage: "quote.bubble")
            }
            .disabled(!track.supportsLyrics)
        }

        if !session.isBrowseOnly {
            Divider()
            Button { toggleFavourites() } label: {
                Label(allFavourite ? "Remove from Favourites" : "Add to Favourites",
                      systemImage: allFavourite ? "heart.slash" : "heart")
            }
            .disabled(contextTracks.contains { favourites.isBusy($0) })
        }
        #if !os(tvOS)
        // One song has a link to share; a multi-row selection doesn't —
        // the rule Instant Mix follows. No share sheet on tvOS either.
        if contextTracks.count == 1 {
            Divider()
            Button { presentShareDialog() } label: {
                Label("Share…", systemImage: "square.and.arrow.up")
            }
            .disabled(track.id == nil || session.currentUser == nil)
        }
        if session.canDownload { downloadAction }
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder private var downloadAction: some View {
        Divider()
        Button {
            if allDownloaded {
                for track in contextTracks { downloads.remove(track) }
            } else {
                for track in contextTracks where !downloads.isDownloaded(track) {
                    downloads.download(track)
                }
            }
        } label: {
            Label(
                allDownloaded ? "Remove Download" : "Download",
                systemImage: allDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
            )
        }
        .disabled(contextTracks.contains { downloads.isBusy($0) })
    }
    #endif

    /// Favourites every track the menu acts on: removes the favourite from
    /// all when all are favourited, otherwise adds only the missing ones (a
    /// mixed selection keeps its favourites rather than flipping them off).
    private func toggleFavourites() {
        if allFavourite {
            for track in contextTracks { favourites.toggle(track) }
        } else {
            for track in contextTracks where !favourites.isFavourite(track) {
                favourites.toggle(track)
            }
        }
    }

    /// Raised from the context menu, so the sheet waits for the menu to
    /// leave the screen first, for the new playlist prompt's reason below.
    private func presentLyrics() {
        Task {
            await Self.waitForPresentationDismissal()
            isPresentingLyrics = true
        }
    }

    #if !os(tvOS)
    /// Raised from the context menu, so the dialog waits for the menu to
    /// leave the screen first, for the new playlist prompt's reason below.
    private func presentShareDialog() {
        Task {
            await Self.waitForPresentationDismissal()
            isPresentingShare = true
        }
    }
    #endif

    // MARK: - Playlist Actions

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

    private static func waitForPresentationDismissal() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    private var newPlaylistMessage: String {
        if contextTracks.count == 1 {
            return "Create a playlist containing “\(track.displayName)”."
        }
        return "Create a playlist containing \(Format.songCount(contextTracks.count))."
    }

    private func perform(_ action: TrackAction) {
        let ids = contextTracks.compactMap(\.id)
        guard !ids.isEmpty else {
            playlistStore.presentActionError(JellyfinError.missingItemIdentifier.errorDescription)
            return
        }
        Task {
            do {
                switch action {
                case .addToPlaylist(let playlistId):
                    try await playlistStore.add(itemIds: ids, toPlaylistWithId: playlistId)
                case .newPlaylist(let name):
                    try await playlistStore.createPlaylist(named: name, itemIds: ids)
                }
            } catch {
                playlistStore.presentActionError(error.userFacingMessage)
            }
        }
    }
}
