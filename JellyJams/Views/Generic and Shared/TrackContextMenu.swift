import SwiftUI

/// The track actions menu — Play, the queue actions, playlist and favourite
/// management, navigation, lyrics, sharing and downloads — for the tracks it
/// acts on, in list order.
///
/// Two hosts share it: a ``TrackRow`` in a list that binds no selection (its
/// menu always acts on that row alone), and the native selection-based menu
/// ``trackListContextMenu(entries:source:onRemoveFromPlaylist:)`` a track List
/// carries on macOS and iOS, where the menu acts on the whole selection —
/// acting on one selected row acts on all.
///
/// The single-track extras (Instant Mix, the artist/album/lyrics navigation,
/// Share) appear only when the menu acts on exactly one track; everything
/// else applies to every track it acts on.
///
/// The menu hosts no sheets itself: a context menu is dismissed the moment
/// its action is chosen, so presentations are handed to the host, which
/// outlives it, once the dismissal has settled.
struct TrackContextMenu: View {
    /// The tracks the menu acts on, in list order.
    let tracks: [BaseItemDto]
    /// What Play means here — the host plays these tracks in their list.
    var onPlay: () -> Void
    /// Set by playlist detail views to expose "Remove from Playlist".
    var onRemoveFromPlaylist: (() -> Void)?
    /// Presentations, answered by the host that outlives the dismissing menu.
    var onAddToPlaylist: ([BaseItemDto]) -> Void
    var onViewLyrics: (BaseItemDto) -> Void
    #if !os(tvOS)
    var onShare: (BaseItemDto) -> Void
    #endif

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(LibraryNavigator.self) private var navigator
    @Environment(FavouriteStore.self) private var favourites
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.offlineBrowsing) private var offlineBrowsing

    /// The one track the single-track extras name, when there is exactly one.
    private var singleTrack: BaseItemDto? { tracks.count == 1 ? tracks.first : nil }

    var body: some View {
        if !tracks.isEmpty {
            if !session.isBrowseOnly { playbackAndPlaylistActions }

            // The artist and album pages load from the server, as do the
            // lyrics, so browsing downloads doesn't offer them — the rule
            // Instant Mix follows. Lyrics stay in the menu for a song the
            // server has none for, disabled, like the now playing screen's
            // lyrics button.
            if !offlineBrowsing, let track = singleTrack {
                navigationActions(for: track)
            }

            if !session.isBrowseOnly {
                Divider()
                Button { toggleFavourites() } label: {
                    Label(allFavourite ? "Remove from Favourites" : "Add to Favourites",
                          systemImage: allFavourite ? "heart.slash" : "heart")
                }
                .disabled(tracks.contains { favourites.isBusy($0) })
            }
            #if !os(tvOS)
            // One song has a link to share; a multi-row selection doesn't —
            // the rule Instant Mix follows. No share sheet on tvOS either.
            if let track = singleTrack {
                Divider()
                Button { present { onShare(track) } } label: {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
                .disabled(track.id == nil || session.currentUser == nil)
            }
            if session.canDownload { downloadAction }
            #endif
        }
    }

    @ViewBuilder private var playbackAndPlaylistActions: some View {
        Button { onPlay() } label: { Label("Play", systemImage: "play.fill") }
        Button { playbackRouter.surface.playNext(tracks) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { playbackRouter.surface.addToQueue(tracks) } label: { Label("Add to Queue", systemImage: "text.append") }
        // Seeded by one song, so it isn't offered for a multi-row selection.
        if let track = singleTrack {
            InstantMixButton(item: track)
        }

        #if !os(tvOS)
        // Copies every track the menu acts on — as library items for the
        // queue and playlists, and as text for other apps.
        Button {
            LibraryItemTransfer.copyToPasteboard(tracks.compactMap(LibraryItemTransfer.init))
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        #endif

        AddToPlaylistButton { onAddToPlaylist(tracks) }

        // The song option covers every track the menu acts on; the album and
        // artist options stay the first track's, as its navigation buttons do.
        if let first = tracks.first {
            BanMenu(item: first, selectedSongIds: tracks.compactMap(\.id))
        }

        if let onRemoveFromPlaylist {
            Button(role: .destructive, action: onRemoveFromPlaylist) {
                Label("Remove from Playlist", systemImage: "minus.circle")
            }
        }
    }

    @ViewBuilder private func navigationActions(for track: BaseItemDto) -> some View {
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
        Button { present { onViewLyrics(track) } } label: {
            Label("View Lyrics", systemImage: "quote.bubble")
        }
        .disabled(!track.supportsLyrics)
    }

    /// Whether every track the menu acts on is favourited — the menu then
    /// removes the favourite from all; otherwise it adds the missing ones.
    private var allFavourite: Bool { tracks.allSatisfy(favourites.isFavourite) }

    /// Favourites every track the menu acts on: removes the favourite from
    /// all when all are favourited, otherwise adds only the missing ones (a
    /// mixed selection keeps its favourites rather than flipping them off).
    private func toggleFavourites() {
        if allFavourite {
            for track in tracks { favourites.toggle(track) }
        } else {
            for track in tracks where !favourites.isFavourite(track) {
                favourites.toggle(track)
            }
        }
    }

    #if !os(tvOS)
    private var allDownloaded: Bool { tracks.allSatisfy(downloads.isDownloaded) }

    @ViewBuilder private var downloadAction: some View {
        Divider()
        Button {
            if allDownloaded {
                for track in tracks { downloads.remove(track) }
            } else {
                for track in tracks where !downloads.isDownloaded(track) {
                    downloads.download(track)
                }
            }
        } label: {
            Label(
                allDownloaded ? "Remove Download" : "Download",
                systemImage: allDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
            )
        }
        .disabled(tracks.contains { downloads.isBusy($0) })
    }
    #endif

    /// Presentations raised in the same turn as a dismissing menu are swallowed.
    private func present(_ action: @escaping () -> Void) {
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            action()
        }
    }
}

#if !os(tvOS)
/// The native selection interactions for a track List, from
/// `contextMenu(forSelectionType:menu:primaryAction:)`: a single click selects
/// and a double click plays on macOS; a tap plays on iOS, and in edit mode (or
/// with shift/command held) it selects instead. The context menu acts on the
/// whole selection — acting on one selected row acts on all.
///
/// The menu receives the selected ids when invoked on a selected row, and an
/// empty set otherwise — an unselected row or empty space — which produces no
/// menu: acting on a row means selecting it first. (On iOS a long-press
/// targets the pressed row even when it isn't selected.)
///
/// tvOS has no such API — and no selection gesture to give a press to — so
/// its rows keep the press-to-play button and per-row menu ``TrackRow``
/// provides.
struct TrackListContextMenu: ViewModifier {
    /// The list's rows in order — what the menu's ids resolve to, and what
    /// Play plays.
    let entries: [TrackEntry]
    /// The collection the list belongs to, for playback's source.
    var source: BaseItemDto?
    /// Set by editable playlist details: removes the entries the menu acts on.
    var onRemoveFromPlaylist: (([BaseItemDto]) -> Void)?

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter

    // The sheets belong to the list, which outlives the dismissing menu; the
    // payload is captured when the action that raises it is chosen.
    @State private var isAddingToPlaylist = false
    @State private var playlistTracks: [BaseItemDto] = []
    @State private var lyricsEntry: TrackEntry?
    @State private var shareEntry: TrackEntry?

    func body(content: Content) -> some View {
        content
            .contextMenu(forSelectionType: String.self) { ids in
                let acted = entries.filter { ids.contains($0.id) }
                if !acted.isEmpty {
                    let removeAction: (() -> Void)? = onRemoveFromPlaylist.map { remove in
                        { remove(acted.map(\.item)) }
                    }
                    TrackContextMenu(
                        tracks: acted.map(\.item),
                        onPlay: { play(acted) },
                        onRemoveFromPlaylist: removeAction,
                        onAddToPlaylist: { tracks in
                            playlistTracks = tracks
                            isAddingToPlaylist = true
                        },
                        onViewLyrics: { track in
                            lyricsEntry = TrackEntry(id: track.playlistEntryKey, item: track)
                        },
                        onShare: { track in
                            shareEntry = TrackEntry(id: track.playlistEntryKey, item: track)
                        }
                    )
                }
            } primaryAction: { ids in
                play(entries.filter { ids.contains($0.id) })
            }
            .sheet(isPresented: $isAddingToPlaylist) {
                PlaylistSheet(source: .tracks(playlistTracks))
            }
            .sheet(item: $lyricsEntry) { entry in
                LyricsView(track: entry.item)
            }
            .sheet(item: $shareEntry) { entry in
                ItemShareDialog(item: entry.item)
            }
    }

    /// Plays the whole list from the first acted-on row — the play a row's
    /// tap used to start. Browse-only sessions play nothing.
    private func play(_ acted: [TrackEntry]) {
        guard !session.isBrowseOnly,
              let first = acted.first,
              let index = entries.firstIndex(of: first)
        else { return }
        playbackRouter.surface.play(entries.map(\.item), startAt: index, source: source)
    }
}

extension View {
    /// Adds the native selection context menu and primary action to a track
    /// List bound to a `Set<String>` selection; macOS and iOS only.
    func trackListContextMenu(
        entries: [TrackEntry],
        source: BaseItemDto? = nil,
        onRemoveFromPlaylist: (([BaseItemDto]) -> Void)? = nil
    ) -> some View {
        modifier(TrackListContextMenu(
            entries: entries,
            source: source,
            onRemoveFromPlaylist: onRemoveFromPlaylist
        ))
    }
}
#endif