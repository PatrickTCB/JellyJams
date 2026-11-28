import Foundation

/// Every library read the UI performs, in one place.
///
/// Views describe *what* they want — a ``LibraryQuery``, an artist's overview,
/// a search term — and this type owns *how* it is fetched, so a screen that
/// goes through it inherits paging, sorting and error handling instead of
/// reimplementing them.
///
/// The client is optional so that a repository always exists, signed in or
/// not. A read attempted while signed out throws
/// ``JellyfinError/notAuthenticated`` rather than quietly doing nothing, which
/// is what used to leave detail screens behind a spinner that never resolved.
struct LibraryRepository: Sendable {
    let client: JellyfinService?

    /// Albums shown on an artist page. High enough to cover any real
    /// discography without paging.
    private static let artistAlbumLimit = 200
    /// Sample of an artist's tracks backing the header's Play/Shuffle buttons.
    private static let artistTrackLimit = 200
    /// Cap on an artist's songs from albums they don't headline. Guest
    /// appearances rarely run this long; the cap is headroom, not a routine
    /// cutoff.
    private static let artistFeatureTrackLimit = 500

    private static let searchGenreLimit = 10
    private static let searchArtistLimit = 12
    private static let searchAlbumLimit = 20
    private static let searchSongLimit = 40
    /// How many lyric matches a search asks the backend for. They lead the
    /// results, so a handful is a highlight, not a second song list.
    private static let searchLyricLimit = 3
    /// The ask behind the search screen's "More lyrics results" button:
    /// the first click widens the highlight to this many, and each further
    /// click adds this many again. The backend's lyric index costs the
    /// same to query at any limit, so the step is a UI rhythm, not a
    /// server budget.
    static let lyricMatchStep = 20
    /// How many matched genres feed the search fold-in. Searching "rock" can
    /// match Rock, Punk Rock and Rock & Roll; beyond a handful the extra ids
    /// lengthen the request without meaningfully changing what is shown.
    private static let searchGenreFoldIn = 5

    private static let genreItemLimit = 100

    /// Length of an instant mix queue. Matches what Jellyfin's own web client
    /// asks for.
    private static let instantMixLimit = 200

    init(client: JellyfinService?) {
        self.client = client
    }

    private func requireClient() throws -> JellyfinService {
        guard let client else { throw JellyfinError.notAuthenticated }
        return client
    }

    // MARK: - Paged lists

    /// Fetches one page of a browsable list. Backs every ``PagedItems``.
    func page(_ query: LibraryQuery, startIndex: Int, limit: Int) async throws -> BaseItemDtoQueryResult {
        let client = try requireClient()
        let filters = query.list.filters

        switch query.list.content {
        case .albums:
            return try await client.getItems(
                includeItemTypes: [.musicAlbum],
                recursive: true,
                sortBy: query.sortBy,
                sortOrder: query.sortOrder,
                filters: filters,
                startIndex: startIndex,
                limit: limit
            )
        case .artists:
            return try await client.getAlbumArtists(
                sortBy: query.sortBy,
                sortOrder: query.sortOrder,
                filters: filters,
                startIndex: startIndex,
                limit: limit
            )
        case .songs:
            return try await client.getItems(
                includeItemTypes: [.audio],
                recursive: true,
                sortBy: query.sortBy,
                sortOrder: query.sortOrder,
                filters: filters,
                startIndex: startIndex,
                limit: limit
            )
        case .playlists:
            return try await playlistPage(query, startIndex: startIndex, limit: limit)
        }
    }

    /// A page of playlists, split by name when the query asks for one half of
    /// the Mixtapes partition.
    ///
    /// The split is applied here rather than by the server. Jellyfin's only
    /// name query is `searchTerm`, which matches anywhere in a name and would
    /// still need a local pass to insist on the ending; and trimming a page in
    /// place would break ``PagedItems``, which advances its start index by the
    /// number of items it was *handed* — so a filtered page would ask for the
    /// same window again forever. A split list is therefore fetched whole and
    /// returned as one complete page, with a total that counts what is actually
    /// shown. An unsplit list pages exactly as before.
    ///
    /// Deliberately no cap on the whole-list fetch: unlike ``JellyfinService``'s
    /// `getPlaylists()`, which feeds a menu that nobody scrolls past a few
    /// hundred entries, this response *is* the screen's content, so a limit
    /// would quietly leave mixtapes out of a large library.
    private func playlistPage(
        _ query: LibraryQuery,
        startIndex: Int,
        limit: Int
    ) async throws -> BaseItemDtoQueryResult {
        let client = try requireClient()
        let nameFilter = query.nameFilter

        let result = try await client.getItems(
            includeItemTypes: [.playlist],
            mediaTypes: [.audio],
            recursive: true,
            sortBy: query.sortBy,
            sortOrder: query.sortOrder,
            filters: query.list.filters,
            startIndex: nameFilter == nil ? startIndex : nil,
            limit: nameFilter == nil ? limit : nil
        )

        guard let nameFilter else { return result }
        let kept = (result.items ?? []).filter { nameFilter.matches($0.name ?? "") }
        return BaseItemDtoQueryResult(
            items: kept,
            startIndex: startIndex,
            totalRecordCount: kept.count
        )
    }

    // MARK: - Home

    /// Which kind of "new music" a home row wants. Albums and artists are
    /// requested separately because each request carries its own limit, and
    /// a mixed one would let the more numerous kind crowd the other out.
    /// The two are also judged by different dates: an album is new when it
    /// joins the library, while an artist surfaces through the premiere
    /// dates of their releases.
    enum LatestKind: Sendable, Equatable {
        case albums
        case artists

        var itemType: ItemType {
            switch self {
            case .albums: .musicAlbum
            case .artists: .musicArtist
            }
        }

        var sortBy: SortBy {
            switch self {
            case .albums: .dateCreated
            case .artists: .premiereDate
            }
        }
    }

    /// The newest music of one kind, newest first: a plain `/Items` query
    /// sorted descending by the kind's own date. `/Items/Latest` was tried
    /// first and proved the weaker source — it keys off when items entered
    /// the library, so an artist only surfaces when their folder is added,
    /// however recent their music.
    func latestItems(_ kind: LatestKind, limit: Int) async throws -> [BaseItemDto] {
        let client = try requireClient()
        guard limit > 0 else { return [] }
        let result = try await client.getItems(
            includeItemTypes: [kind.itemType],
            recursive: true,
            sortBy: kind.sortBy,
            sortOrder: .descending,
            limit: limit
        )
        return result.items ?? []
    }
    
    func mostPlayedItems(_ kind: LatestKind, limit: Int) async throws -> [BaseItemDto] {
        let client = try requireClient()
        guard limit > 0 else { return [] }
        let result = try await client.getItems(
            includeItemTypes: [kind.itemType],
            recursive: true,
            sortBy: .playCount,
            sortOrder: .descending,
            filters: [ItemFilter.isPlayed],
            limit: limit
        )
        return result.items ?? []
    }

    /// Resolves specific item ids, in whatever order the server answers.
    ///
    /// Ids the server no longer knows are simply absent from the result, which
    /// is how the caller tells a deleted item from a failed request: a failure
    /// throws, an answer is authoritative.
    func items(withIds ids: [String]) async throws -> [BaseItemDto] {
        let client = try requireClient()
        guard !ids.isEmpty else { return [] }
        let result = try await client.getItems(recursive: true, ids: ids, limit: ids.count)
        return result.items ?? []
    }

    /// The first `limit` backend-built mixtapes, by name.
    ///
    /// Reuses the same whole-list fetch and name split as the Mixtapes screen:
    /// Jellyfin cannot filter by name ending, so a window applied server-side
    /// could hide matches beyond it.
    func mixtapes(nameFilter: PlaylistNameFilter, limit: Int) async throws -> [BaseItemDto] {
        guard limit > 0 else { return [] }
        let result = try await page(
            LibraryQuery(list: .mixtapePlaylists, nameFilter: nameFilter),
            startIndex: 0,
            limit: limit
        )
        return Array((result.items ?? []).prefix(limit))
    }

    // MARK: - Detail screens

    /// Every audio track belonging to a collection item, in playback order.
    func tracks(for item: BaseItemDto) async throws -> [BaseItemDto] {
        try await requireClient().tracks(for: item)
    }

    /// Removes entries from a playlist; entry ids come from
    /// `BaseItemDto.playlistItemID`, not the track id.
    func removeFromPlaylist(playlistId: String?, entryIds: [String]) async throws {
        try await requireClient().removeFromPlaylist(playlistId: playlistId, entryIds: entryIds)
    }

    /// Moves a playlist entry to a new position; the entry id comes from
    /// `BaseItemDto.playlistItemID`, not the track id.
    func moveInPlaylist(playlistId: String?, entryId: String, to index: Int) async throws {
        try await requireClient().moveItemInPlaylist(playlistId: playlistId, entryId: entryId, to: index)
    }

    struct ArtistOverview: Sendable, Equatable {
        var albums: [BaseItemDto] = []
        var appearsOn: [BaseItemDto] = []
        /// The artist's songs on albums they don't headline, grouped per
        /// album and ordered like `appearsOn`.
        var featuredAlbums: [FeaturedAlbum] = []
        /// Capped random sample of the artist's tracks, backing the header's
        /// Play/Shuffle buttons.
        var playbackSample: [BaseItemDto] = []
        /// Total tracks the artist appears on. `playbackSample` is capped,
        /// so its count is not this.
        var songCount: Int = 0

        /// One "appears on" album and the artist's songs that appear on it.
        struct FeaturedAlbum: Sendable, Equatable, Identifiable {
            let album: BaseItemDto
            let tracks: [BaseItemDto]

            var id: String { album.id ?? album.displayName }
        }
    }

    /// An artist's albums (newest first), albums they only appear on, their
    /// songs on those albums, plus a random sample of their tracks. The
    /// first three are fetched concurrently where possible; the featured
    /// songs need the appears-on ids, so they cost a second round trip.
    func artistOverview(for artist: BaseItemDto) async throws -> ArtistOverview {
        let client = try requireClient()
        // Without an id the underlying queries would drop the artist filter and
        // return the entire library, so refuse rather than mislead.
        guard let artistId = artist.id else { throw JellyfinError.missingItemIdentifier }

        async let albumsResult = client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            sortBy: .productionYear,
            sortOrder: .descending,
            albumArtistIds: [artistId],
            limit: Self.artistAlbumLimit
        )
        // The web app's "Appears On": albums where the artist contributed
        // (compilations, features) without being the album artist.
        async let appearsOnResult = client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            sortBy: .productionYear,
            sortOrder: .descending,
            contributingArtistIds: [artistId],
            limit: Self.artistAlbumLimit
        )
        // The header's Play/Shuffle buttons need a sample of the artist's
        // own songs; the sample's total doubles as the page's song count.
        async let tracksResult = client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            sortBy: .random,
            artistIds: [artistId],
            limit: Self.artistTrackLimit
        )

        let results = try await (albumsResult, appearsOnResult, tracksResult)
        let albums = results.0.items ?? []
        // Servers differ on whether contributingArtistIds also returns albums
        // the artist led, so never show the same album in both sections.
        let ownIds = Set(albums.compactMap(\.id))
        let appearsOn = (results.1.items ?? []).filter { item in
            guard let id = item.id else { return false }
            return !ownIds.contains(id)
        }

        // The artist's songs on those albums can only be asked for once the
        // album ids exist, so this is a deliberate second round trip — and
        // it is skipped entirely for artists with nothing to appear on.
        var featuredAlbums: [ArtistOverview.FeaturedAlbum] = []
        let appearsOnIds = appearsOn.compactMap(\.id)
        if !appearsOnIds.isEmpty {
            let featuredResult = try await client.getItems(
                includeItemTypes: [.audio],
                recursive: true,
                // Disc then track order. The numbers run per album, so
                // albums arrive interleaved; the grouping re-collects them,
                // and each album keeps that disc/track order.
                sortBy: .discAndTrack,
                artistIds: [artistId],
                albumIds: appearsOnIds,
                limit: Self.artistFeatureTrackLimit
            )
            featuredAlbums = Self.featuredAlbums(
                grouping: featuredResult.items ?? [],
                in: appearsOn
            )
        }

        return ArtistOverview(
            albums: albums,
            appearsOn: appearsOn,
            featuredAlbums: featuredAlbums,
            playbackSample: results.2.items ?? [],
            songCount: results.2.totalRecordCount ?? results.2.items?.count ?? 0
        )
    }

    /// Groups guest songs by the album they appear on, ordered like the
    /// "Appears On" grid they sit beneath, keeping each album's server-
    /// supplied disc/track order. Songs whose album is not in `albums` — a
    /// server that ignored the `albumIds` filter, or an item missing its
    /// album id — are dropped rather than shown under a heading nobody can
    /// trace back to the grid.
    private static func featuredAlbums(
        grouping tracks: [BaseItemDto],
        in albums: [BaseItemDto]
    ) -> [ArtistOverview.FeaturedAlbum] {
        var byAlbumId: [String: [BaseItemDto]] = [:]
        for track in tracks {
            guard let albumId = track.albumID else { continue }
            byAlbumId[albumId, default: []].append(track)
        }
        return albums.compactMap { album in
            guard let id = album.id, let albumTracks = byAlbumId[id], !albumTracks.isEmpty else {
                return nil
            }
            return ArtistOverview.FeaturedAlbum(album: album, tracks: albumTracks)
        }
    }

    // MARK: - Similar items

    /// Which "similar to this" lookup a screen wants.
    ///
    /// Jellyfin exposes albums and artists as separate endpoints and they are
    /// not interchangeable, so callers say which they mean rather than having
    /// it guessed from an item type that could be anything.
    enum SimilarKind: Sendable, Equatable {
        case albums
        case artists
    }

    /// Music the server considers similar to `item`.
    ///
    /// `limit` is sent to Jellyfin rather than applied to the response: the
    /// screens showing these ask for exactly as many as they have room to
    /// display, so nothing is fetched that cannot be shown.
    func similarItems(_ kind: SimilarKind, to item: BaseItemDto, limit: Int) async throws -> [BaseItemDto] {
        let client = try requireClient()
        guard limit > 0 else { return [] }
        let result: BaseItemDtoQueryResult
        switch kind {
        case .albums:
            result = try await client.getSimilarAlbums(itemId: item.id, limit: limit)
        case .artists:
            result = try await client.getSimilarArtists(itemId: item.id, limit: limit)
        }
        return result.items ?? []
    }

    // MARK: - Instant mix

    /// A queue of songs the server mixes from `item` — a song, album, artist
    /// or playlist. Anything that isn't a song is dropped, so the result can
    /// go straight to the player.
    func instantMix(for item: BaseItemDto) async throws -> [BaseItemDto] {
        let client = try requireClient()
        let result = try await client.getInstantMix(itemId: item.id, limit: Self.instantMixLimit)
        return (result.items ?? []).filter { $0.itemType == .audio }
    }

    // MARK: - Lyrics

    /// `item`'s lyrics, laid out to read along with the song — empty when the
    /// server has none. An item the server hasn't flagged as having lyrics
    /// isn't asked about at all.
    func lyrics(for item: BaseItemDto) async throws -> LyricTimeline {
        let client = try requireClient()
        guard item.supportsLyrics else { return LyricTimeline() }
        return LyricTimeline(try await client.lyrics(for: item))
    }

    // MARK: - Search

    struct SearchResults: Sendable, Equatable {
        /// Songs the backend matched by their lyrics, best match first —
        /// shown above the name-matched songs, and taken out of them so a
        /// song matching both ways appears once. Empty when no backend is
        /// configured, or its lyric search came back empty or failed.
        var lyricMatches: [BaseItemDto] = []
        var genres: [BaseItemDto] = []
        var artists: [BaseItemDto] = []
        var albums: [BaseItemDto] = []
        var songs: [BaseItemDto] = []

        var isEmpty: Bool {
            lyricMatches.isEmpty && genres.isEmpty && artists.isEmpty && albums.isEmpty && songs.isEmpty
        }

        /// Places lyric matches above the songs and takes them out of the
        /// song list: a song that matched by both lyrics and name is shown
        /// once, where it matched best.
        mutating func foldInLyricMatches(_ matches: [BaseItemDto]) {
            lyricMatches = matches
            let matchedIds = Set(matches.compactMap(\.id))
            songs.removeAll { song in
                guard let id = song.id else { return false }
                return matchedIds.contains(id)
            }
        }
    }

    /// Searches genres, artists, albums and songs concurrently, then folds the
    /// contents of any matched genre into the album and song results.
    ///
    /// The fold-in is what makes a genre name a useful thing to type: searching
    /// "shoegaze" matches no track title, but the user plainly meant the music.
    /// It needs a second round trip because the genres a term matches aren't
    /// known until the first one returns.
    ///
    /// When a backend destination is handed over, its lyric search runs beside
    /// the Jellyfin queries and the matches it picks lead the results. That
    /// side is a silent extra — any failure there leaves the Jellyfin answer
    /// standing rather than failing the search.
    func search(term: String, lyricSearch destination: BackendDestination? = nil) async throws -> SearchResults {
        let client = try requireClient()

        async let genresResult = client.getGenres(
            searchTerm: term,
            limit: Self.searchGenreLimit
        )
        async let artistsResult = client.getAlbumArtists(
            searchTerm: term,
            limit: Self.searchArtistLimit
        )
        async let albumsResult = client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            searchTerm: term,
            limit: Self.searchAlbumLimit
        )
        async let songsResult = client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            searchTerm: term,
            limit: Self.searchSongLimit
        )
        async let lyricMatches = Self.lyricMatches(term: term, limit: Self.searchLyricLimit, destination: destination, client: client)

        let results = try await (genresResult, artistsResult, albumsResult, songsResult)
        var found = SearchResults(
            genres: results.0.items ?? [],
            artists: results.1.items ?? [],
            albums: results.2.items ?? [],
            songs: results.3.items ?? []
        )

        // `getGenres` validates that every item carries an id, so matched
        // genres can always be filtered by id.
        let genreIds = Array(found.genres.compactMap(\.id).prefix(Self.searchGenreFoldIn))
        if !genreIds.isEmpty {
            async let taggedAlbums = client.getItems(
                includeItemTypes: [.musicAlbum],
                recursive: true,
                sortBy: .sortName,
                sortOrder: .ascending,
                genreIds: genreIds,
                limit: Self.searchAlbumLimit
            )
            async let taggedSongs = client.getItems(
                includeItemTypes: [.audio],
                recursive: true,
                sortBy: .random,
                genreIds: genreIds,
                limit: Self.searchSongLimit
            )

            let tagged = try await (taggedAlbums, taggedSongs)
            // Name matches lead: someone typing an exact album title wants it first,
            // even when the title also happens to be a genre.
            found.albums = Self.merged(
                found.albums,
                tagged.0.items ?? [],
                limit: Self.searchAlbumLimit
            )
            found.songs = Self.merged(
                found.songs,
                tagged.1.items ?? [],
                limit: Self.searchSongLimit
            )
        }

        // After the fold-in, so a genre-tagged song that also matched by
        // lyrics is deduplicated too.
        found.foldInLyricMatches(await lyricMatches)
        return found
    }

    /// One widening of the search's lyric matches: the backend's picks
    /// resolved into whole tracks, best match first, and whether another
    /// widening is worth asking for.
    struct MoreLyricMatches: Sendable, Equatable {
        var tracks: [BaseItemDto] = []
        /// Whether the backend matched at least as many songs as were asked
        /// for, so there may be more — or the answer failed, which is not
        /// evidence of exhaustion and leaves the button live for a retry.
        /// Judged on the backend's raw pick count rather than the resolved
        /// tracks, so a pick the Jellyfin server no longer knows doesn't
        /// read as "the backend ran out".
        var hasMore = false
    }

    /// A wider lyric search for the search screen's "More lyrics results"
    /// button: a brand new round trip asking for `limit` matches — not a
    /// re-run of the whole search. The caller folds the tracks into the
    /// results already on screen, and reads ``MoreLyricMatches/hasMore``
    /// to know when the button should grey out.
    ///
    /// Silent for the same reason the lyric side of a search is: the
    /// matches are an extra, so no backend, an unreachable one or a refusal
    /// all read as "no tracks" rather than a failed screen. A failed answer
    /// keeps `hasMore` true — not having heard back is not having heard
    /// "that's all".
    func moreLyricMatches(term: String, limit: Int, destination: BackendDestination?) async -> MoreLyricMatches {
        guard let client = try? requireClient(), let destination else { return MoreLyricMatches() }
        do {
            let picks = try await LyricSearch.picks(
                query: term,
                limit: limit,
                destination: destination,
                client: client
            )
            return MoreLyricMatches(tracks: picks.tracks, hasMore: picks.count >= limit)
        } catch {
            return MoreLyricMatches(tracks: [], hasMore: true)
        }
    }

    /// The lyric side of a search: the backend's picks resolved into whole
    /// tracks, in the order it matched them — or nothing at all.
    ///
    /// Silent by design: lyric matches are an extra, so no backend, an
    /// unreachable one, a refusal, or picks the server no longer knows all
    /// read as "no lyric matches" rather than a failed search. The round
    /// trip itself is ``LyricSearch``'s, the same one Siri's lyric-match
    /// intent runs; only the silence is this screen's.
    private static func lyricMatches(
        term: String,
        limit: Int,
        destination: BackendDestination?,
        client: JellyfinService
    ) async -> [BaseItemDto] {
        guard let destination else { return [] }
        return (try? await LyricSearch.tracks(
            query: term,
            limit: limit,
            destination: destination,
            client: client
        )) ?? []
    }

    /// Appends `additional` to `primary`, skipping items already present and
    /// trimming to `limit`. An album matching both by name and by genre must
    /// appear once.
    private static func merged(
        _ primary: [BaseItemDto],
        _ additional: [BaseItemDto],
        limit: Int
    ) -> [BaseItemDto] {
        var seen = Set(primary.compactMap(\.id))
        var combined = primary
        for item in additional {
            guard let id = item.id, seen.insert(id).inserted else { continue }
            combined.append(item)
        }
        return Array(combined.prefix(limit))
    }

    // MARK: - Genres

    /// The albums and artists tagged with a genre.
    struct GenreContents: Sendable, Equatable {
        var artists: [BaseItemDto] = []
        var albums: [BaseItemDto] = []

        var isEmpty: Bool { artists.isEmpty && albums.isEmpty }
    }

    /// Everything in one genre, in a single request.
    ///
    /// Albums and artists are asked for together and split by type here. That
    /// keeps the screen to one round trip, at the cost of a limit shared
    /// between the two kinds rather than one each.
    func genreContents(_ genre: GenreRef) async throws -> GenreContents {
        let client = try requireClient()
        // Prefer the id. Only a genre taken from an item's name-only metadata
        // lacks one, and Jellyfin matches those by exact name.
        let ids = genre.genreId.map { [$0] }
        let names = genre.genreId == nil ? [genre.name] : nil

        let result = try await client.getItems(
            includeItemTypes: [.musicAlbum, .musicArtist],
            recursive: true,
            sortBy: .sortName,
            sortOrder: .ascending,
            genres: names,
            genreIds: ids,
            limit: Self.genreItemLimit
        )

        let items = result.items ?? []
        return GenreContents(
            artists: items.filter { $0.itemType == .musicArtist },
            albums: items.filter { $0.itemType == .musicAlbum }
        )
    }

    // MARK: - Artwork

    /// Artwork for an item, or `nil` when signed out or the item has no image.
    /// Returning `nil` rather than throwing keeps this usable inline in a view
    /// body, where a missing image is a placeholder and not an error.
    func artworkURL(for item: BaseItemDto, size: Int) -> URL? {
        client?.artworkURL(for: item, size: size)
    }
}
