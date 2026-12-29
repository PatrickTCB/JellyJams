import Foundation
import XCTest
@testable import JellyJams

/// Covers the translation from UI intent (a ``LibraryQuery``, an artist, a
/// search term) into the Jellyfin requests actually sent. These assertions are
/// the contract every browse screen depends on, so a query built wrongly here
/// shows up as a failing test rather than a screen full of the wrong items.
final class LibraryRepositoryTests: XCTestCase {
    private var recorder = RequestRecorder()

    override func setUp() {
        super.setUp()
        recorder = RequestRecorder()
    }

    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    // MARK: - Paged lists

    func testAlbumsQueryRequestsAlbumsRecursivelyWithoutFilters() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .albums))

        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["MusicAlbum"])
        XCTAssertEqual(request.value(for: "recursive"), "true")
        XCTAssertTrue(request.values(for: "filters").isEmpty)
    }

    func testArtistsQueryRequestsArtists() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .artists))

        XCTAssertEqual(request.values(for: "includeItemTypes"), ["MusicArtist"])
        XCTAssertTrue(request.values(for: "filters").isEmpty)
    }

    func testSongsQueryRequestsAudio() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .songs))

        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertTrue(request.values(for: "filters").isEmpty)
    }

    func testPlaylistsQueryRestrictsToAudioPlaylists() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .playlists))

        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Playlist"])
        XCTAssertEqual(request.values(for: "mediaTypes"), ["Audio"])
        XCTAssertTrue(request.values(for: "fields").contains("CanDelete"))
    }

    /// Each favourite list must request the same item type as its browse
    /// counterpart, adding only the favourite filter.
    func testFavouriteListsAddTheFavouriteFilterToTheirBrowseCounterpart() async throws {
        let expected: [(LibraryList, String)] = [
            (.favouriteSongs, "Audio"),
            (.favouriteAlbums, "MusicAlbum"),
            (.favouriteArtists, "MusicArtist"),
        ]

        for (list, itemType) in expected {
            let request = try await recordPage(for: LibraryQuery(list: list))

            XCTAssertEqual(request.values(for: "includeItemTypes"), [itemType], "\(list)")
            XCTAssertEqual(request.values(for: "filters"), ["IsFavorite"], "\(list)")
        }
    }

    func testBrowseListsNeverRequestTheFavouriteFilter() async throws {
        for list in [LibraryList.albums, .artists, .songs, .playlists] {
            let request = try await recordPage(for: LibraryQuery(list: list))

            XCTAssertTrue(request.values(for: "filters").isEmpty, "\(list)")
        }
    }

    func testQuerySortAndWindowReachTheServer() async throws {
        let query = LibraryQuery(list: .songs, sortBy: .dateCreated, sortOrder: .descending)
        let request = try await recordPage(for: query, startIndex: 40, limit: 20)

        XCTAssertEqual(request.values(for: "sortBy"), ["DateCreated", "SortName"])
        XCTAssertEqual(request.value(for: "sortOrder"), "Descending")
        XCTAssertEqual(request.value(for: "startIndex"), "40")
        XCTAssertEqual(request.value(for: "limit"), "20")
    }

    /// Sort defaults live on the list, so a query built without an explicit
    /// sort still asks the server for a sensible order.
    func testQueryDefaultsToTheListsOwnSort() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .albums))

        XCTAssertEqual(request.values(for: "sortBy"), ["AlbumArtist", "PremiereDate", "SortName"])
        XCTAssertEqual(request.value(for: "sortOrder"), "Ascending")
    }

    // MARK: - Shuffle sample

    func testShuffleSampleForSongsRequestsRandomAudioUpToLimit() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let payload = itemsPayload([("song-2", "Audio"), ("song-1", "Audio")])
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let songs = try await TestFixtures.stubbedRepository().shuffleSample(for: .songs)

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertEqual(request.value(for: "recursive"), "true")
        XCTAssertEqual(request.values(for: "sortBy"), ["Random"])
        XCTAssertEqual(request.value(for: "startIndex"), "0")
        XCTAssertEqual(request.value(for: "limit"), "300")
        XCTAssertTrue(request.values(for: "filters").isEmpty)
        XCTAssertEqual(songs.compactMap(\.id), ["song-2", "song-1"])
    }

    func testShuffleSampleForFavouriteSongsAddsTheFavouriteFilter() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let payload = itemsPayload([("fav-1", "Audio")])
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let songs = try await TestFixtures.stubbedRepository().shuffleSample(for: .favouriteSongs)

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertEqual(request.values(for: "filters"), ["IsFavorite"])
        XCTAssertEqual(request.values(for: "sortBy"), ["Random"])
        XCTAssertEqual(request.value(for: "startIndex"), "0")
        XCTAssertEqual(request.value(for: "limit"), "300")
        XCTAssertEqual(songs.compactMap(\.id), ["fav-1"])
    }

    func testShuffleSampleWithZeroLimitNeverReachesTheNetwork() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let songs = try await TestFixtures.stubbedRepository().shuffleSample(for: .songs, limit: 0)

        XCTAssertTrue(songs.isEmpty)
        XCTAssertTrue(recorder.all.isEmpty)
    }

    // MARK: - Mixtape playlist split

    /// The backend's mixtapes are recognised by their name, which Jellyfin
    /// cannot query for, so the split is applied to what the server returns.
    func testMixtapePlaylistsKeepOnlyTheGeneratedNames() async throws {
        stubPlaylists(["Chill_automatic", "Road Trip", "Focus_AUTOMATIC"])

        let result = try await splitPage(of: .mixtapePlaylists, .endsWith("_automatic"))

        XCTAssertEqual(result.items?.compactMap(\.id), ["Chill_automatic", "Focus_AUTOMATIC"])
    }

    /// The ordinary playlist list is the other half of the same split: a
    /// mixtape shown in both places is a mixtape the user cannot find.
    func testPlaylistListGivesUpTheGeneratedNames() async throws {
        stubPlaylists(["Chill_automatic", "Road Trip", "Focus_AUTOMATIC"])

        let result = try await splitPage(of: .playlists, .notEndsWith("_automatic"))

        XCTAssertEqual(result.items?.compactMap(\.id), ["Road Trip"])
    }

    /// The total must count what is actually shown. `PagedItems` compares it
    /// against the items it was handed to decide the list is finished, so a
    /// server total for the unsplit library would have it paging forever.
    func testASplitListReportsTheNumberOfPlaylistsItKept() async throws {
        stubPlaylists(["Chill_automatic", "Road Trip", "Focus_AUTOMATIC"])

        let result = try await splitPage(of: .mixtapePlaylists, .endsWith("_automatic"))

        XCTAssertEqual(result.totalRecordCount, 2)
        XCTAssertEqual(result.startIndex, 0)
    }

    /// A split with nothing to keep is an empty list, not the whole library.
    func testASplitListWithNoMatchesIsEmpty() async throws {
        stubPlaylists(["Road Trip", "Gym"])

        let result = try await splitPage(of: .mixtapePlaylists, .endsWith("_automatic"))

        XCTAssertEqual(result.items, [])
        XCTAssertEqual(result.totalRecordCount, 0)
    }

    /// The rule cannot be sent to the server, so a window would hide every
    /// match beyond it: a split list is fetched whole, in one request.
    func testASplitListIsFetchedWhole() async throws {
        let request = try await recordPage(
            for: LibraryQuery(list: .mixtapePlaylists, nameFilter: .endsWith("_automatic")),
            startIndex: 40,
            limit: 20
        )

        XCTAssertNil(request.value(for: "limit"))
        XCTAssertNil(request.value(for: "startIndex"))
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Playlist"])
        XCTAssertEqual(request.values(for: "mediaTypes"), ["Audio"])
    }

    /// Paging is untouched while the feature is off, which is every install
    /// until somebody switches it on.
    func testAnUnsplitPlaylistListStillAsksForItsWindow() async throws {
        let request = try await recordPage(for: LibraryQuery(list: .playlists), startIndex: 40, limit: 20)

        XCTAssertEqual(request.value(for: "startIndex"), "40")
        XCTAssertEqual(request.value(for: "limit"), "20")
    }

    // MARK: - Artist overview

    func testArtistOverviewFetchesAlbumsAndTracksForThatArtistOnly() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository()
            .artistOverview(for: TestFixtures.item(id: "artist-id", type: .musicArtist))

        let requests = recorder.all
        XCTAssertEqual(requests.count, 3)

        let albumQueries = requests.filter { $0.values(for: "includeItemTypes") == ["MusicAlbum"] }
        XCTAssertEqual(albumQueries.count, 2)

        let albums = try XCTUnwrap(albumQueries.first { !$0.values(for: "albumArtistIds").isEmpty })
        XCTAssertEqual(albums.values(for: "albumArtistIds"), ["artist-id"])
        XCTAssertEqual(albums.value(for: "sortOrder"), "Descending")

        let appearsOn = try XCTUnwrap(albumQueries.first { !$0.values(for: "contributingArtistIds").isEmpty })
        XCTAssertEqual(appearsOn.values(for: "contributingArtistIds"), ["artist-id"])
        XCTAssertTrue(
            appearsOn.values(for: "albumArtistIds").isEmpty,
            "Sending both filters would AND them, leaving only albums the artist led twice"
        )

        let tracks = try XCTUnwrap(requests.first { $0.values(for: "includeItemTypes") == ["Audio"] })
        XCTAssertEqual(tracks.values(for: "artistIds"), ["artist-id"])
        XCTAssertTrue(
            requests.allSatisfy { $0.values(for: "albumIds").isEmpty },
            "An artist with nothing to appear on asks no guest-song question"
        )
    }

    /// An artist with no id would otherwise have its filter dropped from the
    /// query, quietly returning the entire library as that artist's albums.
    func testArtistOverviewRefusesAnArtistWithoutAnIdentifier() async {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        do {
            _ = try await TestFixtures.stubbedRepository()
                .artistOverview(for: BaseItemDto(type: .musicArtist))
            XCTFail("Expected a missing identifier error")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
        XCTAssertTrue(recorder.all.isEmpty, "No request should be sent for an unidentified artist")
    }

    func testArtistOverviewSeparatesAlbumsFromTracks() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            let id: String
            let type: String
            if !recorded.values(for: "albumArtistIds").isEmpty {
                id = "album-1"; type = "MusicAlbum"
            } else if !recorded.values(for: "contributingArtistIds").isEmpty {
                id = "appears-1"; type = "MusicAlbum"
            } else {
                id = "track-1"; type = "Audio"
            }
            // The sample is capped, so its total must come from
            // TotalRecordCount, not the returned item count.
            let total = type == "Audio" ? 42 : 1
            let payload = Data(#"{"Items":[{"Id":"\#(id)","Name":"\#(id)","Type":"\#(type)"}],"TotalRecordCount":\#(total),"StartIndex":0}"#.utf8)
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let overview = try await TestFixtures.stubbedRepository()
            .artistOverview(for: TestFixtures.item(id: "artist-id", type: .musicArtist))

        XCTAssertEqual(overview.albums.compactMap(\.id), ["album-1"])
        XCTAssertEqual(overview.appearsOn.compactMap(\.id), ["appears-1"])
        XCTAssertEqual(overview.playbackSample.compactMap(\.id), ["track-1"])
        XCTAssertEqual(overview.songCount, 42)
        XCTAssertTrue(
            overview.featuredAlbums.isEmpty,
            "A guest song from an album outside the appears-on list has no heading to join"
        )
    }

    /// The artist's songs on albums they don't headline, asked for by album
    /// id once those albums are known, and regrouped under them — a second
    /// round trip, in the grid's own order.
    func testArtistOverviewGroupsGuestSongsUnderTheirAppearsOnAlbums() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            let payload: Data
            if !recorded.values(for: "albumIds").isEmpty {
                // Interleaved disc/track order across two albums, as the
                // sort sends them; one song carries no album id at all.
                payload = Data(#"""
                {"Items":[
                  {"Id":"new-1","Type":"Audio","AlbumId":"appears-2","ParentIndexNumber":1,"IndexNumber":1},
                  {"Id":"old-1","Type":"Audio","AlbumId":"appears-1","ParentIndexNumber":1,"IndexNumber":1},
                  {"Id":"new-2","Type":"Audio","AlbumId":"appears-2","ParentIndexNumber":1,"IndexNumber":2},
                  {"Id":"old-2","Type":"Audio","AlbumId":"appears-1","ParentIndexNumber":1,"IndexNumber":2},
                  {"Id":"orphan","Type":"Audio"}
                ],"TotalRecordCount":5,"StartIndex":0}
                """#.utf8)
            } else if !recorded.values(for: "contributingArtistIds").isEmpty {
                payload = itemsPayload([("appears-2", "MusicAlbum"), ("appears-1", "MusicAlbum")])
            } else if !recorded.values(for: "albumArtistIds").isEmpty {
                payload = itemsPayload([("album-1", "MusicAlbum")])
            } else {
                payload = emptyItemsPayload
            }
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let overview = try await TestFixtures.stubbedRepository()
            .artistOverview(for: TestFixtures.item(id: "artist-id", type: .musicArtist))

        let featured = try XCTUnwrap(recorder.all.first { !$0.values(for: "albumIds").isEmpty })
        XCTAssertEqual(featured.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertEqual(featured.values(for: "albumIds"), ["appears-2", "appears-1"])
        XCTAssertEqual(
            featured.values(for: "artistIds"),
            ["artist-id"],
            "Without the artist filter the request would return the album's every track"
        )
        XCTAssertEqual(
            featured.values(for: "sortBy"),
            ["ParentIndexNumber", "IndexNumber", "SortName"]
        )

        // Groups follow the appears-on grid (newest first), and each album's
        // songs keep their disc/track order despite arriving interleaved.
        XCTAssertEqual(overview.featuredAlbums.map(\.id), ["appears-2", "appears-1"])
        XCTAssertEqual(overview.featuredAlbums[0].tracks.compactMap(\.id), ["new-1", "new-2"])
        XCTAssertEqual(overview.featuredAlbums[1].tracks.compactMap(\.id), ["old-1", "old-2"])
    }

    /// Servers differ on whether a contributing-artist query also returns
    /// albums the artist led; either way an album must not appear in both
    /// sections of the artist page.
    func testArtistOverviewAppearsOnDropsAlbumsTheArtistLed() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            guard !recorded.values(for: "albumArtistIds").isEmpty
                    || !recorded.values(for: "contributingArtistIds").isEmpty else {
                return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
            }
            let isOwnAlbums = !recorded.values(for: "albumArtistIds").isEmpty
            let items = isOwnAlbums
                ? [("album-1", "MusicAlbum")]
                : [("album-1", "MusicAlbum"), ("appears-1", "MusicAlbum")]
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload(items))
        }

        let overview = try await TestFixtures.stubbedRepository()
            .artistOverview(for: TestFixtures.item(id: "artist-id", type: .musicArtist))

        XCTAssertEqual(overview.albums.compactMap(\.id), ["album-1"])
        XCTAssertEqual(overview.appearsOn.compactMap(\.id), ["appears-1"])
    }

    // MARK: - Search

    func testSearchQueriesGenresArtistsAlbumsAndSongsWithTheSameTerm() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().search(term: "portishead")

        let requests = recorder.all
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(Set(requests.compactMap { $0.value(for: "searchTerm") }), ["portishead"])
        XCTAssertEqual(requests.filter { $0.path == "/jellyfin/Genres" }.count, 1)
        XCTAssertEqual(
            Set(requests.flatMap { $0.values(for: "includeItemTypes") }),
            ["MusicArtist", "MusicAlbum", "Audio", "MusicGenre"]
        )
    }

    func testSearchSortsResultsIntoTheirSections() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            guard recorded.path != "/jellyfin/Genres" else {
                return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
            }
            let type = recorded.values(for: "includeItemTypes").first ?? "Audio"
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([(type + "-1", type)]))
        }

        let results = try await TestFixtures.stubbedRepository().search(term: "x")

        XCTAssertEqual(results.artists.compactMap(\.id), ["MusicArtist-1"])
        XCTAssertEqual(results.albums.compactMap(\.id), ["MusicAlbum-1"])
        XCTAssertEqual(results.songs.compactMap(\.id), ["Audio-1"])
        XCTAssertFalse(results.isEmpty)
    }

    /// A genre name matches the genre, not track titles — and search no
    /// longer folds the genre's contents into the song/album lists. The
    /// genre chip is the result; browsing it is a tap away. (Typing a vibe
    /// to get music is Text to Tunes' job, not search's.)
    func testSearchDoesNotFoldGenreContentsIntoSongsAndAlbums() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/jellyfin/Genres" {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("genre-1", "MusicGenre")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository().search(term: "shoegaze")

        XCTAssertEqual(results.genres.compactMap(\.id), ["genre-1"])
        XCTAssertTrue(results.albums.isEmpty)
        XCTAssertTrue(results.songs.isEmpty)
        XCTAssertEqual(recorder.all.count, 4, "One request per section, no fold-in round trip")
        XCTAssertTrue(recorder.all.allSatisfy { $0.values(for: "genreIds").isEmpty })
    }

    /// Albums and songs are name-sorted so a later page reliably continues
    /// the first — the precondition for paging them with "More results".
    func testSearchNameSortsAlbumsAndSongsForStablePaging() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().search(term: "x")

        for type in ["MusicAlbum", "Audio"] {
            let request = try XCTUnwrap(recorder.all.first { $0.values(for: "includeItemTypes") == [type] })
            XCTAssertEqual(request.values(for: "sortBy"), ["SortName"])
            XCTAssertEqual(request.values(for: "sortOrder"), ["Ascending"])
        }
    }

    func testEmptySearchResultsReportThemselvesAsEmpty() {
        XCTAssertTrue(LibraryRepository.SearchResults().isEmpty)
        XCTAssertTrue(LibraryRepository.GenreContents().isEmpty)
    }

    /// A term that matches only a genre still has something to show.
    func testSearchResultsWithOnlyGenresAreNotEmpty() {
        let results = LibraryRepository.SearchResults(
            genres: [TestFixtures.item(id: "genre-1", type: .musicGenre)]
        )

        XCTAssertFalse(results.isEmpty)
    }

    // MARK: - Search lyric matches

    /// With a backend configured, the term goes to `/lyric-search` beside
    /// the Jellyfin queries, capped at three songs, and the picks come back
    /// as whole tracks in the backend's match order — even though the
    /// Jellyfin server answered its ids query in its own order.
    func testSearchAsksTheBackendForLyricMatchesBesideTheJellyfinQueries() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(["lyric-1", "lyric-2"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("lyric-2", "Audio"), ("lyric-1", "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository()
            .search(term: "hello darkness", lyricSearch: lyricDestination)

        let lyricRequest = try XCTUnwrap(recorder.all.first { $0.path == "/lyric-search" })
        XCTAssertEqual(lyricRequest.method, "GET")
        XCTAssertEqual(lyricRequest.value(for: "userID"), "user-id")
        XCTAssertEqual(lyricRequest.value(for: "query"), "hello darkness")
        XCTAssertEqual(lyricRequest.value(for: "limit"), "3")
        XCTAssertEqual(results.lyricMatches.compactMap(\.id), ["lyric-1", "lyric-2"], "The backend's match order leads")
    }

    /// Lyric matches lead the screen, but the sections are independent
    /// lenses: a song matched by both lyrics and name appears in both — the
    /// song "Iron Maiden" can be a lyric match and a song match at once.
    func testLyricMatchesAndSongMatchesAreIndependentLenses() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(["song-1", "lyric-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("song-1", "Audio"), ("lyric-1", "Audio")]))
            }
            if recorded.values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("song-1", "Audio"), ("song-2", "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository()
            .search(term: "x", lyricSearch: lyricDestination)

        XCTAssertEqual(results.lyricMatches.compactMap(\.id), ["song-1", "lyric-1"])
        XCTAssertEqual(results.songs.compactMap(\.id), ["song-1", "song-2"], "song-1 stays in Songs too — no cross-section de-dup")
    }

    /// No backend configured is the ordinary search: nothing is asked of
    /// any backend, and the results carry no lyric section.
    func testSearchWithoutABackendNeverAsksForLyricMatches() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository().search(term: "portishead")

        XCTAssertTrue(recorder.all.allSatisfy { $0.path != "/lyric-search" })
        XCTAssertTrue(results.lyricMatches.isEmpty)
    }

    /// The lyric side is a silent extra: a backend that cannot answer must
    /// not cost the user the Jellyfin results they would have had anyway.
    func testAFailedLyricSearchLeavesTheJellyfinResultsStanding() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 500), Data())
            }
            if recorded.values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("song-1", "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository()
            .search(term: "x", lyricSearch: lyricDestination)

        XCTAssertEqual(results.songs.compactMap(\.id), ["song-1"])
        XCTAssertTrue(results.lyricMatches.isEmpty)
    }

    func testEmptyLyricPicksCostNoResolutionRequest() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let payload = RecordedRequest(request).path == "/lyric-search"
                ? self.lyricSearchPayload([])
                : emptyItemsPayload
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let results = try await TestFixtures.stubbedRepository()
            .search(term: "x", lyricSearch: lyricDestination)

        XCTAssertTrue(results.lyricMatches.isEmpty)
        XCTAssertTrue(recorder.all.allSatisfy { $0.values(for: "ids").isEmpty }, "Nothing picked is nothing to resolve")
    }

    /// One dead pick should not cost the whole answer — the same rule
    /// queue extensions resolve by.
    func testLyricPicksTheServerNoLongerKnowsAreDropped() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(["gone-1", "lyric-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("lyric-1", "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository()
            .search(term: "x", lyricSearch: lyricDestination)

        XCTAssertEqual(results.lyricMatches.compactMap(\.id), ["lyric-1"])
    }

    /// The lyric widening behind "More results": a brand new
    /// `/lyric-search` asking for the given limit — not a re-run of the
    /// whole search — resolved in the backend's match order even though
    /// the Jellyfin server answered its ids query in its own order. As
    /// many picks as asked for means there may be more.
    func testMoreLyricMatchesAsksForTheLimitAndKeepsTheBackendOrder() async throws {
        let ids = (1...20).map { "lyric-\($0)" }
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(ids))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload(ids.reversed().map { (id: $0, type: "Audio") }))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let answer = await TestFixtures.stubbedRepository()
            .moreLyricMatches(term: "hello darkness", limit: 20, destination: lyricDestination)

        let lyricRequest = try XCTUnwrap(recorder.all.first { $0.path == "/lyric-search" })
        XCTAssertEqual(lyricRequest.method, "GET")
        XCTAssertEqual(lyricRequest.value(for: "userID"), "user-id")
        XCTAssertEqual(lyricRequest.value(for: "query"), "hello darkness")
        XCTAssertEqual(lyricRequest.value(for: "limit"), "20")
        XCTAssertEqual(answer.tracks.compactMap(\.id), ids, "The backend's match order leads")
        XCTAssertTrue(answer.hasMore, "As many picks as asked for leaves room for more")
        XCTAssertEqual(recorder.all.count, 2, "Only the lyric search and its ids resolution — the Jellyfin results are not asked again")
    }

    /// Fewer picks than asked for is the whole match set: the signal for
    /// the button to grey out.
    func testMoreLyricMatchesReportsExhaustionWhenTheBackendReturnsFewerThanAsked() async throws {
        let ids = (1...20).map { "lyric-\($0)" }
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(ids))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload(ids.map { (id: $0, type: "Audio") }))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let answer = await TestFixtures.stubbedRepository()
            .moreLyricMatches(term: "x", limit: 40, destination: lyricDestination)

        XCTAssertEqual(try XCTUnwrap(recorder.all.first { $0.path == "/lyric-search" }).value(for: "limit"), "40")
        XCTAssertEqual(answer.tracks.count, 20)
        XCTAssertFalse(answer.hasMore, "Twenty picks out of forty asked for is all there is")
    }

    /// Exhaustion is judged on the backend's raw pick count, not the
    /// resolved tracks: a pick the Jellyfin server no longer knows is
    /// dropped in resolution, and must not grey the button out early.
    func testDeadPicksDoNotReadAsExhaustion() async throws {
        let ids = (1...19).map { "lyric-\($0)" }
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(ids + ["gone-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload(ids.map { (id: $0, type: "Audio") }))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let answer = await TestFixtures.stubbedRepository()
            .moreLyricMatches(term: "x", limit: 20, destination: lyricDestination)

        XCTAssertEqual(answer.tracks.compactMap(\.id), ids)
        XCTAssertTrue(answer.hasMore, "The backend picked twenty; one dead pick is not the backend running out")
    }

    /// No backend configured, or nobody signed in, is nothing to ask: the
    /// wider search stays as silent as the lyric side of an ordinary search.
    func testMoreLyricMatchesWithoutABackendOrSignInAsksNothing() async {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let backendless = await TestFixtures.stubbedRepository().moreLyricMatches(term: "x", limit: 20, destination: nil)
        let signedOut = await TestFixtures.signedOutRepository().moreLyricMatches(term: "x", limit: 20, destination: lyricDestination)

        XCTAssertTrue(backendless.tracks.isEmpty)
        XCTAssertFalse(backendless.hasMore)
        XCTAssertTrue(signedOut.tracks.isEmpty)
        XCTAssertFalse(signedOut.hasMore)
        XCTAssertTrue(recorder.all.isEmpty)
    }

    /// The wider search is the same silent extra: a backend that cannot
    /// answer adds nothing rather than throwing — but not having heard
    /// back is not having heard "that's all", so the button stays live.
    func testAFailedMoreLyricSearchIsSilentButLeavesMoreToAskFor() async {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 500), Data())
        }

        let answer = await TestFixtures.stubbedRepository()
            .moreLyricMatches(term: "x", limit: 20, destination: lyricDestination)

        XCTAssertTrue(answer.tracks.isEmpty)
        XCTAssertTrue(answer.hasMore)
    }

    // MARK: - Search paging

    /// A full page leaves room for more; a short one is the end. The flags
    /// are what drive the "More results" button.
    func testSearchFlagsSectionsWithMoreWhenAPageIsFull() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload((1...40).map { (id: "song-\($0)", type: "Audio") }))
            }
            if recorded.values(for: "includeItemTypes") == ["MusicAlbum"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "album-1", type: "MusicAlbum"), (id: "album-2", type: "MusicAlbum")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository().search(term: "x")

        XCTAssertTrue(results.hasMoreSongs, "A full page of 40 may have more")
        XCTAssertFalse(results.hasMoreAlbums, "Two albums out of 20 asked for is the end")
        XCTAssertFalse(results.hasMoreGenres)
        XCTAssertFalse(results.hasMoreArtists)
        XCTAssertTrue(results.canLoadMore)
    }

    func testSearchWithEveryPageShortHasNothingMoreToLoad() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let results = try await TestFixtures.stubbedRepository().search(term: "x")

        XCTAssertFalse(results.canLoadMore)
    }

    /// "More results" pages each live section from its loaded count, appends
    /// the page, and leaves exhausted sections alone — no request for them.
    func testMoreSearchResultsPagesEachSectionFromItsLoadedCount() async throws {
        let current = LibraryRepository.SearchResults(
            songs: [TestFixtures.item(id: "song-1"), TestFixtures.item(id: "song-2")],
            hasMoreSongs: true
        )
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            if RecordedRequest(request).values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "song-3", type: "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let next = await TestFixtures.stubbedRepository()
            .moreSearchResults(term: "x", after: current, lyricLimit: 20)

        XCTAssertEqual(next.songs.compactMap(\.id), ["song-1", "song-2", "song-3"])
        XCTAssertFalse(next.hasMoreSongs, "A short page is the end")
        let songRequest = try XCTUnwrap(recorder.all.first { $0.values(for: "includeItemTypes") == ["Audio"] })
        XCTAssertEqual(songRequest.value(for: "startIndex"), "2", "The offset is the loaded count")
        XCTAssertEqual(recorder.all.count, 1, "Exhausted sections and the backend-less lyric side cost nothing")
    }

    func testMoreSearchResultsWithEverythingExhaustedAsksNothing() async throws {
        let current = LibraryRepository.SearchResults(songs: [TestFixtures.item(id: "song-1")])
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let next = await TestFixtures.stubbedRepository()
            .moreSearchResults(term: "x", after: current, lyricLimit: 20)

        XCTAssertEqual(next, current)
        XCTAssertTrue(recorder.all.isEmpty)
    }

    /// The lyric side widens to the given limit and replaces the highlight,
    /// while the song list stays untouched — no cross-section de-dup.
    func testMoreSearchResultsWidensLyricsWithoutDedupingSongs() async throws {
        let ids = (1...20).map { "song-\($0)" }
        let current = LibraryRepository.SearchResults(
            lyricMatches: [TestFixtures.item(id: "song-1")],
            songs: [TestFixtures.item(id: "song-1"), TestFixtures.item(id: "song-2")],
            hasMoreLyrics: true
        )
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/lyric-search" {
                return (try emptyResponse(for: request, statusCode: 200), self.lyricSearchPayload(ids))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload(ids.map { (id: $0, type: "Audio") }))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let next = await TestFixtures.stubbedRepository()
            .moreSearchResults(term: "x", after: current, lyricLimit: 20, lyricSearch: lyricDestination)

        XCTAssertEqual(next.lyricMatches.compactMap(\.id), ids)
        XCTAssertEqual(next.songs.compactMap(\.id), ["song-1", "song-2"], "song-1 stays in Songs too")
        XCTAssertTrue(next.hasMoreLyrics)
        XCTAssertEqual(try XCTUnwrap(recorder.all.first { $0.path == "/lyric-search" }).value(for: "limit"), "20")
    }

    /// A failed page is silent: the loaded results stand and the section
    /// stays live for a retry, rather than failing the screen.
    func testMoreSearchResultsKeepsResultsWhenAPageFails() async throws {
        let current = LibraryRepository.SearchResults(
            songs: [TestFixtures.item(id: "song-1")],
            hasMoreSongs: true
        )
        URLProtocolStub.handler = { request in
            if RecordedRequest(request).values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 500), Data())
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let next = await TestFixtures.stubbedRepository()
            .moreSearchResults(term: "x", after: current, lyricLimit: 20)

        XCTAssertEqual(next.songs.compactMap(\.id), ["song-1"])
        XCTAssertTrue(next.hasMoreSongs, "A failure is not exhaustion")
    }

    /// Pages are de-duped against their own section defensively, in case the
    /// library shifted and a page overlaps what is already loaded.
    func testMoreSearchResultsDedupesAPageAgainstItsOwnSection() async throws {
        let current = LibraryRepository.SearchResults(
            songs: [TestFixtures.item(id: "song-1")],
            hasMoreSongs: true
        )
        URLProtocolStub.handler = { request in
            if RecordedRequest(request).values(for: "includeItemTypes") == ["Audio"] {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "song-1", type: "Audio"), (id: "song-2", type: "Audio")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let next = await TestFixtures.stubbedRepository()
            .moreSearchResults(term: "x", after: current, lyricLimit: 20)

        XCTAssertEqual(next.songs.compactMap(\.id), ["song-1", "song-2"], "The overlapping song-1 is not added twice")
    }

    /// A term that matches only lyrics still has something to show.
    func testSearchResultsWithOnlyLyricMatchesAreNotEmpty() {
        let results = LibraryRepository.SearchResults(
            lyricMatches: [TestFixtures.item(id: "lyric-1")]
        )

        XCTAssertFalse(results.isEmpty)
    }

    // MARK: - Genre contents

    /// One recursive request for both kinds, so the screen costs a single
    /// round trip.
    func testGenreContentsRequestsAlbumsAndArtistsInOneRecursiveRequest() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository()
            .genreContents(GenreRef(id: "genre-id", name: "Shoegaze"))

        let requests = recorder.all
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(Set(request.values(for: "includeItemTypes")), ["MusicAlbum", "MusicArtist"])
        XCTAssertEqual(request.value(for: "recursive"), "true")
        XCTAssertEqual(request.values(for: "genreIds"), ["genre-id"])
        XCTAssertTrue(
            request.values(for: "genres").isEmpty,
            "Sending the name alongside the id would AND the two filters"
        )
    }

    /// Genres taken from an item's name-only metadata have no id, so they are
    /// matched by name instead.
    func testGenreContentsFiltersByNameWhenTheGenreHasNoIdentifier() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().genreContents(GenreRef(name: "Shoegaze"))

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.values(for: "genres"), ["Shoegaze"])
        XCTAssertTrue(request.values(for: "genreIds").isEmpty)
    }

    /// Both kinds arrive interleaved in one response, so the split is done
    /// here rather than by the server.
    func testGenreContentsSplitsTheResponseByItemType() async throws {
        URLProtocolStub.handler = { request in
            let payload = itemsPayload([
                ("album-1", "MusicAlbum"),
                ("artist-1", "MusicArtist"),
                ("album-2", "MusicAlbum")
            ])
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let contents = try await TestFixtures.stubbedRepository()
            .genreContents(GenreRef(id: "genre-id", name: "Shoegaze"))

        XCTAssertEqual(contents.artists.compactMap(\.id), ["artist-1"])
        XCTAssertEqual(contents.albums.compactMap(\.id), ["album-1", "album-2"])
        XCTAssertFalse(contents.isEmpty)
    }

    // MARK: - Similar items

    /// Each kind must reach its own endpoint. Albums and artists are separate
    /// Jellyfin routes, and asking the wrong one returns other people's music.
    func testSimilarItemsRequestTheEndpointMatchingTheKind() async throws {
        let expected: [(LibraryRepository.SimilarKind, ItemType, String)] = [
            (.albums, .musicAlbum, "/jellyfin/Albums/item-id/Similar"),
            (.artists, .musicArtist, "/jellyfin/Artists/item-id/Similar")
        ]

        for (kind, type, path) in expected {
            let request = try await recordSimilar(kind, type: type, limit: 5)
            XCTAssertEqual(request.path, path)
        }
    }

    /// The limit is the server's job, not a trim applied afterwards: the screens
    /// ask for exactly what they can show, so a wider window must fetch more
    /// rather than the app fetching a fixed number and discarding the rest.
    func testSimilarItemsAskTheServerForExactlyTheNumberRequested() async throws {
        for limit in [3, 5] {
            let request = try await recordSimilar(.albums, type: .musicAlbum, limit: limit)
            XCTAssertEqual(request.value(for: "limit"), String(limit))
        }
    }

    /// A layout that has not measured itself yet has room for nothing, and
    /// `limit=0` asks Jellyfin for the whole list. Short-circuiting keeps that
    /// request off the wire entirely.
    func testSimilarItemsSendNoRequestWhenThereIsNoRoomToShowAny() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 0
        )

        XCTAssertTrue(similar.isEmpty)
        XCTAssertTrue(recorder.all.isEmpty, "A zero limit must not reach the network")
    }

    func testSimilarItemsReturnWhatTheServerSuggests() async throws {
        URLProtocolStub.handler = { request in
            let payload = itemsPayload([("album-1", "MusicAlbum"), ("album-2", "MusicAlbum")])
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 5
        )

        XCTAssertEqual(similar.compactMap(\.id), ["album-1", "album-2"])
    }

    /// A backend destination hands the lookup to `/similar`: the engine's
    /// picks come back as whole items in the order it ranked them — even
    /// though the Jellyfin server answered the ids query in its own order —
    /// and Jellyfin's own similar endpoint is never asked.
    func testSimilarItemsPreferTheBackendWhenADestinationIsHandedOver() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/similar" {
                return (try emptyResponse(for: request, statusCode: 200), self.similarPayload(albumIDs: ["album-2", "album-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("album-1", "MusicAlbum"), ("album-2", "MusicAlbum")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 5,
            backend: similarDestination
        )

        XCTAssertEqual(similar.compactMap(\.id), ["album-2", "album-1"], "The backend's ranking leads")
        let backendRequest = try XCTUnwrap(recorder.all.first { $0.path == "/similar" })
        XCTAssertEqual(backendRequest.method, "GET")
        XCTAssertEqual(backendRequest.value(for: "userID"), "user-id")
        XCTAssertEqual(backendRequest.value(for: "itemID"), "item-id")
        XCTAssertEqual(backendRequest.value(for: "type"), "album")
        XCTAssertEqual(backendRequest.value(for: "limit"), "5")
        XCTAssertTrue(
            recorder.all.allSatisfy { $0.path != "/jellyfin/Albums/item-id/Similar" },
            "Jellyfin's own endpoint is only the fallback"
        )
    }

    /// The artist kind asks the backend for artists and reads the artist
    /// list out of the answer.
    func testSimilarItemsAskTheBackendForTheKindMatchingTheRequest() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let recorded = RecordedRequest(request)
            if recorded.path == "/similar" {
                return (try emptyResponse(for: request, statusCode: 200), self.similarPayload(artistIDs: ["artist-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("artist-1", "MusicArtist")]))
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .artists,
            to: TestFixtures.item(id: "item-id", type: .musicArtist),
            limit: 5,
            backend: similarDestination
        )

        XCTAssertEqual(similar.compactMap(\.id), ["artist-1"])
        let backendRequest = try XCTUnwrap(recorder.all.first { $0.path == "/similar" })
        XCTAssertEqual(backendRequest.value(for: "type"), "artist")
    }

    /// The backend is a preference, not a gate: a request that fails falls
    /// back to Jellyfin's own similar endpoint rather than failing the row.
    func testSimilarItemsFallBackToJellyfinWhenTheBackendFails() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/similar" {
                return (try emptyResponse(for: request, statusCode: 500), Data())
            }
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("album-1", "MusicAlbum")]))
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 5,
            backend: similarDestination
        )

        XCTAssertEqual(similar.compactMap(\.id), ["album-1"])
    }

    /// An empty backend answer — the engine may not have finished its initial
    /// scan — also falls back, so the row still suggests what Jellyfin knows.
    func testSimilarItemsFallBackToJellyfinWhenTheBackendAnswersEmpty() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/similar" {
                return (try emptyResponse(for: request, statusCode: 200), self.similarPayload())
            }
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("album-1", "MusicAlbum")]))
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 5,
            backend: similarDestination
        )

        XCTAssertEqual(similar.compactMap(\.id), ["album-1"])
    }

    /// Picks the server no longer knows resolve to nothing, which is not an
    /// answer worth showing — Jellyfin's own suggestions stand in.
    func testSimilarItemsFallBackToJellyfinWhenNoPickResolves() async throws {
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            if recorded.path == "/similar" {
                return (try emptyResponse(for: request, statusCode: 200), self.similarPayload(albumIDs: ["gone-1"]))
            }
            if !recorded.values(for: "ids").isEmpty {
                return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
            }
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("album-1", "MusicAlbum")]))
        }

        let similar = try await TestFixtures.stubbedRepository().similarItems(
            .albums,
            to: TestFixtures.item(id: "item-id", type: .musicAlbum),
            limit: 5,
            backend: similarDestination
        )

        XCTAssertEqual(similar.compactMap(\.id), ["album-1"])
    }

    // MARK: - Instant mix

    func testInstantMixRequestsTheItemsInstantMixEndpointForTheSeed() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().instantMix(
            for: TestFixtures.item(id: "album-id", type: .musicAlbum)
        )

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.path, "/jellyfin/Items/album-id/InstantMix")
        XCTAssertEqual(request.value(for: "userId"), "user-id")
        XCTAssertEqual(request.value(for: "limit"), "200")
    }

    /// The result goes straight to the player, so anything that isn't a song
    /// must not reach the queue.
    func testInstantMixKeepsOnlySongsInServerOrder() async throws {
        URLProtocolStub.handler = { request in
            let payload = itemsPayload([
                ("song-2", "Audio"),
                ("album-1", "MusicAlbum"),
                ("song-1", "Audio")
            ])
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let mix = try await TestFixtures.stubbedRepository().instantMix(
            for: TestFixtures.item(id: "artist-id", type: .musicArtist)
        )

        XCTAssertEqual(mix.compactMap(\.id), ["song-2", "song-1"])
    }

    func testInstantMixRequiresAnItemIdentifier() async {
        do {
            _ = try await TestFixtures.stubbedRepository().instantMix(for: BaseItemDto(name: "No ID"))
            XCTFail("Expected missingItemIdentifier")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    func testInstantMixIsOfferedForSongsAlbumsArtistsAndPlaylistsOnly() {
        for type in [ItemType.audio, .musicAlbum, .musicArtist, .playlist] {
            XCTAssertTrue(TestFixtures.item(id: "id", type: type).supportsInstantMix, "\(type)")
        }
        for type in [ItemType.musicGenre, .genre, .folder] {
            XCTAssertFalse(TestFixtures.item(id: "id", type: type).supportsInstantMix, "\(type)")
        }
        XCTAssertFalse(BaseItemDto(name: "No ID", type: .musicAlbum).supportsInstantMix)
    }

    // MARK: - Lyrics

    func testLyricsAreFetchedAndLaidOutForItemsTheServerFlags() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            let payload = Data(#"{"Lyrics":[{"Start":0,"Text":"Line one"},{"Start":10000000,"Text":"Line two"}]}"#.utf8)
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }

        let timeline = try await TestFixtures.stubbedRepository().lyrics(
            for: BaseItemDto(hasLyrics: true, id: "song-id", type: .audio)
        )

        XCTAssertEqual(recorder.all.map(\.path), ["/jellyfin/Audio/song-id/Lyrics"])
        XCTAssertEqual(timeline.lines, ["Line one", "Line two"])
        XCTAssertEqual(timeline.currentLineIndex(at: 1), 1)
    }

    /// The server only has lyrics for the items it flags, so asking about any
    /// other would be a wasted round trip ending in a 404.
    func testLyricsAreNotRequestedForItemsWithoutThem() async throws {
        URLProtocolStub.handler = { [recorder] request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 404), Data())
        }

        let timeline = try await TestFixtures.stubbedRepository().lyrics(
            for: BaseItemDto(hasLyrics: false, id: "song-id", type: .audio)
        )

        XCTAssertTrue(timeline.isEmpty)
        XCTAssertTrue(recorder.all.isEmpty)
    }

    // MARK: - Home

    /// Each home row asks `/Items` for its own kind, newest first, sorted by
    /// the date that makes the kind "new": albums by the day they joined
    /// the library, artists by premiere date.
    func testLatestItemsAskTheItemsEndpointSortedByTheKindsOwnDate() async throws {
        let albums = try await recordLatest(.albums)
        XCTAssertEqual(albums.path, "/jellyfin/Items")
        XCTAssertEqual(albums.values(for: "includeItemTypes"), ["MusicAlbum"])
        XCTAssertEqual(albums.values(for: "sortBy"), ["DateCreated", "SortName"])
        XCTAssertEqual(albums.value(for: "sortOrder"), "Descending")
        XCTAssertEqual(albums.value(for: "recursive"), "true")
        XCTAssertEqual(albums.value(for: "limit"), "10")

        let artists = try await recordLatest(.artists)
        XCTAssertEqual(artists.values(for: "includeItemTypes"), ["MusicArtist"])
        XCTAssertEqual(artists.values(for: "sortBy"), ["PremiereDate", "SortName"])
        XCTAssertEqual(artists.value(for: "sortOrder"), "Descending")
        XCTAssertEqual(artists.value(for: "recursive"), "true")
    }

    func testIdLookupForwardsEveryId() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (
                try emptyResponse(for: request, statusCode: 200),
                itemsPayload([("album-2", "MusicAlbum"), ("album-1", "MusicAlbum")])
            )
        }

        let items = try await TestFixtures.stubbedRepository().items(withIds: ["album-1", "album-2"])

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.values(for: "ids"), ["album-1", "album-2"])
        XCTAssertEqual(
            items.compactMap(\.id),
            ["album-2", "album-1"],
            "The server's order is kept; whoever resolves pins reorders them"
        )
    }

    func testIdLookupWithNoIdsNeverReachesTheNetwork() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let items = try await TestFixtures.stubbedRepository().items(withIds: [])

        XCTAssertTrue(items.isEmpty)
        XCTAssertTrue(recorder.all.isEmpty)
    }

    func testMixtapesKeepOnlyMixtapesAndStopAtTheLimit() async throws {
        stubPlaylists(["Chill_automatic", "Road Trip", "Focus_automatic", "Workout_automatic"])

        let mixtapes = try await TestFixtures.stubbedRepository().mixtapes(
            nameFilter: .endsWith("_automatic"),
            limit: 3
        )

        XCTAssertEqual(mixtapes.compactMap(\.id), ["Chill_automatic", "Focus_automatic", "Workout_automatic"])
    }

    // MARK: - Signed out

    /// Every read must fail loudly when signed out. Returning empty results
    /// instead is what used to leave screens stuck behind a spinner.
    func testEveryReadThrowsWhenSignedOut() async {
        let repository = TestFixtures.signedOutRepository()

        await assertNotAuthenticated {
            _ = try await repository.page(LibraryQuery(list: .albums), startIndex: 0, limit: 10)
        }
        await assertNotAuthenticated {
            _ = try await repository.shuffleSample(for: .songs)
        }
        await assertNotAuthenticated {
            _ = try await repository.tracks(for: TestFixtures.item(id: "album-id", type: .musicAlbum))
        }
        await assertNotAuthenticated {
            _ = try await repository.artistOverview(for: TestFixtures.item(id: "artist-id", type: .musicArtist))
        }
        await assertNotAuthenticated {
            _ = try await repository.search(term: "anything")
        }
        await assertNotAuthenticated {
            _ = try await repository.genreContents(GenreRef(id: "genre-id", name: "Shoegaze"))
        }
        await assertNotAuthenticated {
            _ = try await repository.similarItems(
                .albums,
                to: TestFixtures.item(id: "album-id", type: .musicAlbum),
                limit: 5
            )
        }
        await assertNotAuthenticated {
            _ = try await repository.latestItems(.albums, limit: 10)
        }
        await assertNotAuthenticated {
            _ = try await repository.instantMix(for: TestFixtures.item(id: "album-id", type: .musicAlbum))
        }
        await assertNotAuthenticated {
            _ = try await repository.items(withIds: ["album-id"])
        }
        await assertNotAuthenticated {
            _ = try await repository.mixtapes(nameFilter: .endsWith("_automatic"), limit: 3)
        }
        await assertNotAuthenticated {
            _ = try await repository.lyrics(for: BaseItemDto(hasLyrics: true, id: "song-id", type: .audio))
        }
    }

    /// Artwork is the one read that returns `nil` rather than throwing, because
    /// it is consumed inline in view bodies where a missing image is a
    /// placeholder and not an error.
    func testArtworkURLIsNilWhenSignedOutAndResolvesWhenSignedIn() {
        let track = BaseItemDto(albumID: "album-id", albumPrimaryImageTag: "tag", id: "track-id", type: .audio)

        XCTAssertNil(TestFixtures.signedOutRepository().artworkURL(for: track, size: 96))
        XCTAssertNotNil(TestFixtures.stubbedRepository().artworkURL(for: track, size: 96))
    }

    // MARK: - Helpers

    /// A backend destination for the lyric side of a search, pointed at the
    /// stub loader like every other backend test.
    private var lyricDestination: BackendDestination {
        BackendDestination(backend: TestFixtures.stubbedBackend(), userID: "user-id")
    }

    /// A backend destination for the similar-items lookup, pointed at the
    /// stub loader like every other backend test.
    private var similarDestination: BackendDestination {
        BackendDestination(backend: TestFixtures.stubbedBackend(), userID: "user-id")
    }

    /// A `/lyric-search` body in the backend's own shape.
    private func lyricSearchPayload(_ ids: [String]) -> Data {
        let encoded = ids.map { "\"\($0)\"" }.joined(separator: ",")
        return Data(#"{"MatchingTrackIDs":[\#(encoded)],"Count":\#(ids.count)}"#.utf8)
    }

    /// A `/similar` body in the backend's own shape, with the given ids in
    /// the lists the album and artist kinds read.
    private func similarPayload(albumIDs: [String] = [], artistIDs: [String] = []) -> Data {
        let albums = albumIDs.map { "\"\($0)\"" }.joined(separator: ",")
        let artists = artistIDs.map { "\"\($0)\"" }.joined(separator: ",")
        let count = albumIDs.count + artistIDs.count
        return Data(#"{"MatchingTrackIDs":[],"MatchingAlbumIDs":[\#(albums)],"MatchingArtistIDs":[\#(artists)],"Count":\#(count)}"#.utf8)
    }

    /// Serves one page of playlists named after the given strings.
    private func stubPlaylists(_ names: [String]) {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: names))
        }
    }

    /// Fetches the first page of a name-split playlist list.
    private func splitPage(
        of list: LibraryList,
        _ nameFilter: PlaylistNameFilter
    ) async throws -> BaseItemDtoQueryResult {
        try await TestFixtures.stubbedRepository().page(
            LibraryQuery(list: list, nameFilter: nameFilter),
            startIndex: 0,
            limit: 50
        )
    }

    /// Sends one page request for `query` and returns what reached the network.
    private func recordPage(
        for query: LibraryQuery,
        startIndex: Int = 0,
        limit: Int = 50
    ) async throws -> RecordedRequest {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository()
            .page(query, startIndex: startIndex, limit: limit)

        return try XCTUnwrap(recorder.all.first)
    }

    /// Sends one home latest-items request and returns what reached the network.
    private func recordLatest(_ kind: LibraryRepository.LatestKind) async throws -> RecordedRequest {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().latestItems(kind, limit: 10)

        return try XCTUnwrap(recorder.all.first)
    }

    /// Sends one similar-items request and returns what reached the network.
    private func recordSimilar(
        _ kind: LibraryRepository.SimilarKind,
        type: ItemType,
        limit: Int
    ) async throws -> RecordedRequest {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await TestFixtures.stubbedRepository().similarItems(
            kind,
            to: TestFixtures.item(id: "item-id", type: type),
            limit: limit
        )

        return try XCTUnwrap(recorder.all.first)
    }

    private func assertNotAuthenticated(
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("Expected notAuthenticated", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? JellyfinError, .notAuthenticated, file: file, line: line)
        }
    }
}
