import SwiftUI

struct ArtistDetailView: View {
    let artist: BaseItemDto

    /// Cap on genres inferred from an artist's albums. A long discography can
    /// touch a dozen adjacent genres, and a wall of chips stops being a useful
    /// summary of what the artist sounds like.
    private static let derivedGenreLimit = 8

    @Environment(SessionStore.self) private var session
    @Environment(LibraryCache.self) private var cache
    @Environment(PlaybackRouter.self) private var playbackRouter
    @Environment(PlaylistStore.self) private var playlistStore
    @State private var loader = LoadableModel(LibraryRepository.ArtistOverview())
    @State private var contentWidth: CGFloat = 0
    /// The remote's wrap-to-top focus target: the header's Play button.
    @FocusState private var isTopFocused: Bool
    /// Whether the similar row rendered tiles — it loads its own contents,
    /// and the focus wrap needs to know what the page's bottom section is.
    @State private var similarHasContent = false

    private var overview: LibraryRepository.ArtistOverview { loader.value }

    /// macOS only: suggestion tiles stop growing at 80% of the header cover,
    /// so the row reads as suggestions instead of outweighing the artist the
    /// page is about. Other platforms keep the full-width flexible tiles.
    private var similarTileMaxWidth: CGFloat? {
        #if os(macOS)
        CollectionHeader.artworkWidth * 0.8
        #else
        nil
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                CollectionHeader(
                    item: artist,
                    subtitle: Format.albumAndSongCount(overview.albums.count, overview.songCount),
                    isCircular: true,
                    canPlay: !overview.playbackSample.isEmpty,
                    onPlay: { playbackRouter.surface.play(overview.playbackSample, source: artist) },
                    onShuffle: { playbackRouter.surface.play(overview.playbackSample, shuffled: true, source: artist) },
                    topFocus: $isTopFocused,
                    showsContextMenuButton: true
                )
                .remoteFocusSection()

                if overview.albums.isEmpty, overview.appearsOn.isEmpty, loader.isPending {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if let errorMessage = loader.errorMessage,
                          overview.albums.isEmpty,
                          overview.appearsOn.isEmpty,
                          overview.playbackSample.isEmpty {
                    LoadFailureOverlay(title: "Couldn’t Load Artist", message: errorMessage) {
                        await load()
                        return loader.errorMessage == nil
                    }
                } else {
                    albumSection(title: "Albums", albums: overview.albums, isFocusBottom: focusBottom == .albums)
                        .remoteFocusSection()
                    albumSection(title: "Appears On", albums: overview.appearsOn, isFocusBottom: focusBottom == .appearsOn)
                        .remoteFocusSection()
                    featuredSection
                        .remoteFocusSection()
                }

                GenreChips(
                    genres: genres,
                    onWrapDown: focusBottom == .genres ? { isTopFocused = true } : nil
                )
                .remoteFocusSection()

                SimilarItemsSection(
                    kind: .artists,
                    item: artist,
                    availableWidth: contentWidth,
                    maxTileWidth: similarTileMaxWidth,
                    onHasContentChange: { similarHasContent = $0 },
                    onWrapDown: focusBottom == .similar ? { isTopFocused = true } : nil
                )
                .remoteFocusSection()
            }
            .padding()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        #if !os(tvOS)
        // tvOS would render this as a large heading over the content,
        // duplicating the name CollectionHeader already shows.
        .navigationTitle(artist.displayName)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: cache.loadKey(artist.id)) { await load() }
    }

    /// The artist's own genres, falling back to the genres of their albums.
    /// Jellyfin doesn't reliably tag artist entries themselves, so without the
    /// fallback the section would be missing for most artists even when every
    /// one of their albums is tagged.
    private var genres: [GenreRef] {
        let own = artist.genreRefs
        guard own.isEmpty else { return own }
        let fromAlbums = overview.albums.flatMap(\.genreRefs).uniquedByName
        return Array(fromAlbums.prefix(Self.derivedGenreLimit))
    }

    private func load() async {
        await loader.load { try await session.library.artistOverview(for: artist) }
    }

    /// The page's bottom-most focus section, where a down press wraps back to
    /// the header's controls. The similar row reports whether it rendered;
    /// the rest is known from the overview.
    private var focusBottom: FocusBottom {
        if similarHasContent { return .similar }
        if !genres.isEmpty { return .genres }
        if !overview.featuredAlbums.isEmpty { return .featured }
        if !overview.appearsOn.isEmpty { return .appearsOn }
        return .albums
    }

    private enum FocusBottom { case albums, appearsOn, featured, genres, similar }

    /// A headed album grid — "Albums" and "Appears On". Renders nothing for an
    /// empty list so sections the artist has no entries in leave no gap.
    @ViewBuilder
    private func albumSection(title: LocalizedStringKey, albums: [BaseItemDto], isFocusBottom: Bool = false) -> some View {
        if !albums.isEmpty {
            Text(title)
                .font(.title2.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160 * ArtworkImage.sizeMultiplier), spacing: 16)], spacing: 20) {
                ForEach(albums) { album in
                    NavigationLink(value: album) {
                        ItemGridCell(item: album)
                    }
                    .buttonStyle(.plain)
                    .itemContextMenu(for: album)
                    .remotePlayAction(playAction(for: album))
                    .remoteFocusWrapItem(isFocusBottom && album.id == albums.last?.id ? { isTopFocused = true } : nil)
                }
            }
        }
    }

    /// The artist's songs on albums they don't headline — the same albums as
    /// the "Appears On" grid above, listed by track instead. No artwork and
    /// no section heading: the grid has already shown each cover, and every
    /// group titles itself with the album and its artist.
    @ViewBuilder
    private var featuredSection: some View {
        ForEach(overview.featuredAlbums) { group in
            VStack(alignment: .leading, spacing: 8) {
                Text(featuredTitle(for: group.album))
                    .font(.title2.bold())
                ForEach(Array(group.tracks.enumerated()), id: \.element.id) { index, track in
                    TrackRow(
                        track: track,
                        tapBehavior: .play,
                        onWrapDown: focusBottom == .featured
                            && group == overview.featuredAlbums.last
                            && index == group.tracks.count - 1
                            ? { isTopFocused = true } : nil
                    ) {
                        playbackRouter.surface.play(group.tracks, startAt: index, source: group.album)
                    }
                    .remotePlayAction { playbackRouter.surface.play(group.tracks, startAt: index, source: group.album) }
                }
            }
        }
    }

    /// "Album Name - Album Artist" for a featured-songs group. Falls back to
    /// the album name alone when the server left the album artist off.
    private func featuredTitle(for album: BaseItemDto) -> String {
        guard let artist = album.subtitleAlbumArtist else { return album.displayName }
        return "\(album.displayName) - \(artist)"
    }

    /// What the Siri Remote's play/pause button does while an album tile
    /// holds focus and nothing is loaded: start the album, the same play the
    /// context menu offers. Failures land in the root-hosted alert, as the
    /// menu's and Instant Mix's do.
    private func playAction(for album: BaseItemDto) -> () -> Void {
        {
            Task {
                do {
                    let tracks = try await session.library.tracks(for: album)
                    guard !tracks.isEmpty else {
                        throw JellyfinError.emptyCollection(album.displayName)
                    }
                    playbackRouter.surface.play(tracks, source: album)
                } catch where !error.isCancellation {
                    playlistStore.presentActionError(error.userFacingMessage)
                } catch {}
            }
        }
    }
}
