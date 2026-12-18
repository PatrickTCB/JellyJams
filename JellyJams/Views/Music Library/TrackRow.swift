import SwiftUI

/// A single track row used in the album and playlist details, the songs,
/// favourites and downloads lists, search results, and an artist's featured
/// songs.
///
/// In lists that bind a selection (album/playlist details, Songs, Favourites,
/// Downloads) the row is bare on macOS and iOS: the List's native
/// ``trackListContextMenu(entries:source:onRemoveFromPlaylist:)`` owns the
/// single-click selection, the double-click (macOS) or tap (iOS) playback, and
/// the context menu that acts on the whole selection. Lists that bind no
/// selection (search results, an artist's featured songs) set ``tapBehavior``
/// to `.play`, which makes the whole row a play button with its own context
/// menu. tvOS has no selection API: there every row plays on press, with its
/// own menu. Secondary actions live in the context menu and (on iOS) swipe
/// actions; on macOS and iOS the row also offers itself to drag sessions and
/// the Copy command (see ``LibraryItemTransfer``).
struct TrackRow: View {
    let track: BaseItemDto
    var showArtwork = false
    /// How the row answers a tap; see ``TapBehavior``.
    var tapBehavior: TapBehavior = .select
    /// Whether the row offers itself to drag sessions. Editable playlist
    /// rows stand down: their drag belongs to reordering. Copy is unaffected.
    var allowsDrag = true
    /// Set by playlist detail views to expose "Remove from Playlist" in the
    /// context menu and (on iOS) trailing swipe actions.
    var onRemoveFromPlaylist: (() -> Void)?
    /// The remote's wrap-to-top action, attached to the row's play button
    /// while this is the hosting page's bottom-most row; nil leaves it plain.
    var onWrapDown: (() -> Void)?
    /// The row's own play action — used by `.play` lists and on tvOS. In
    /// `.select` lists on macOS and iOS the List's primary action plays
    /// instead, and this goes unused.
    var onPlay: () -> Void

    /// How the row answers a tap. `.select` (the default) leaves the row bare
    /// for the enclosing list's native selection interactions — a single
    /// click selects and a double-click plays on macOS; a tap plays on iOS
    /// unless the list is in edit mode, where it selects. `.play` makes the
    /// whole row a plain button that starts playback, for lists that bind no
    /// selection of their own. Ignored on tvOS, where every row plays on
    /// press.
    enum TapBehavior {
        /// The row belongs to the enclosing list's selection interactions.
        case select
        /// The whole row is a plain button that starts playback.
        case play
    }

    @Environment(SessionStore.self) private var session
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(FavouriteStore.self) private var favourites
    @Environment(DownloadStore.self) private var downloads
    /// Inside the Downloads section the row must issue no requests on appear.
    @Environment(\.offlineBrowsing) private var offlineBrowsing

    @State private var isAddingToPlaylist = false
    @State private var isPresentingLyrics = false
    #if !os(tvOS)
    @State private var isPresentingShare = false
    #endif

    /// Downloaded artwork comes from disk and is never re-requested; see
    /// ``ArtworkImage`` and ``DownloadStore/localArtworkURL(for:)``.
    private var localArtworkURL: URL? { downloads.localArtworkURL(for: track) }

    /// The current track on whichever device is being listened to — the
    /// monitored one while handover controls it, else this device's own.
    private var isCurrent: Bool { playbackRouter.surface.currentItem?.id == track.id }
    private var isFavourite: Bool { favourites.isFavourite(track) }
    #if !os(tvOS)
    private var isDownloaded: Bool { downloads.isDownloaded(track) }
    #endif

    var body: some View {
        playTarget
            #if !os(tvOS)
            .libraryItemTransferable(track, allowsDrag: allowsDrag)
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

    /// The row's tap behaviour. Browse-only sessions get a bare label — no
    /// playback to offer. Otherwise `.play` lists (and every tvOS row) wrap
    /// the label in a plain button with the row's own context menu, while
    /// `.select` lists on macOS and iOS keep the row bare: the List's native
    /// selection interactions own the click, the tap and the menu.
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
        #if os(tvOS)
        playButton
            .contextMenu { rowMenu }
            .sheet(isPresented: $isAddingToPlaylist) {
                PlaylistSheet(source: .tracks([track]))
            }
            .sheet(isPresented: $isPresentingLyrics) { LyricsView(track: track) }
        #else
        switch tapBehavior {
        case .play:
            playButton
                .contextMenu { rowMenu }
                .sheet(isPresented: $isAddingToPlaylist) {
                    PlaylistSheet(source: .tracks([track]))
                }
                .sheet(isPresented: $isPresentingLyrics) { LyricsView(track: track) }
                .sheet(isPresented: $isPresentingShare) { ItemShareDialog(item: track) }
        case .select:
            rowLabel
        }
        #endif
    }

    private var playButton: some View {
        Button(action: onPlay) { rowLabel }
            .buttonStyle(.plain)
            .remoteFocusWrapItem(onWrapDown)
    }

    /// The menu of a row that owns its own actions — a `.play` list's row, or
    /// any tvOS row — acting on this track alone.
    @ViewBuilder private var rowMenu: some View {
        #if os(tvOS)
        TrackContextMenu(
            tracks: [track],
            onPlay: onPlay,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onAddToPlaylist: { _ in isAddingToPlaylist = true },
            onViewLyrics: { _ in isPresentingLyrics = true }
        )
        #else
        TrackContextMenu(
            tracks: [track],
            onPlay: onPlay,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onAddToPlaylist: { _ in isAddingToPlaylist = true },
            onViewLyrics: { _ in isPresentingLyrics = true },
            onShare: { _ in isPresentingShare = true }
        )
        #endif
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
}