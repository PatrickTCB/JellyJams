import Foundation
import XCTest
@testable import JellyJams

final class JellyfinServiceTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    func testItemQueryPreservesBasePathAndUsesCommaDelimitedGenreIDs() async throws {
        URLProtocolStub.handler = { request in
            let components = try XCTUnwrap(
                request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            )
            XCTAssertEqual(components.path, "/jellyfin/Items")
            let query = components.queryItems ?? []
            let genreIDs = query
                .filter { $0.name == "genreIds" }
                .compactMap(\.value)
                .flatMap { $0.split(separator: ",").map(String.init) }
            XCTAssertEqual(genreIDs, ["genre-one", "genre-two"])
            XCTAssertEqual(query.last(where: { $0.name == "recursive" })?.value, "true")
            XCTAssertEqual(query.last(where: { $0.name == "userId" })?.value, "user-id")

            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: components.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            let data = Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8)
            return (response, data)
        }

        let client = makeClient()
        _ = try await client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            genreIds: ["genre-one", "genre-two"]
        )
    }

    func testItemQueryRejectsItemsWithoutIdentifiers() async {
        URLProtocolStub.handler = { request in
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            let data = Data(#"{"Items":[{"Name":"Missing ID"}],"TotalRecordCount":1,"StartIndex":0}"#.utf8)
            return (response, data)
        }

        do {
            _ = try await makeClient().getItems()
            XCTFail("Expected an incomplete SDK item to be rejected")
        } catch JellyfinError.missingItemIdentifier {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Id lookups

    func testItemLookupByIdsSendsTheIdsFilter() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().getItems(recursive: true, ids: ["album-1", "album-2"])

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.values(for: "ids"), ["album-1", "album-2"])
    }

    /// The album lookup a playlist download fills its songs' attribution
    /// from: album items by id, sent in batches to stay clear of server URL
    /// length limits, like playlist additions.
    func testAlbumsByIdsSendsBatchedAlbumItemLookups() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let ids = (0 ..< 150).map { "album-\($0)" }
        _ = try await makeClient().albums(byIds: ids)

        let requests = recorder.all
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests.map(\.path)), ["/jellyfin/Items"])
        for request in requests {
            XCTAssertEqual(request.values(for: "includeItemTypes"), ["MusicAlbum"])
        }
        XCTAssertEqual(requests[0].values(for: "ids").count, 100)
        XCTAssertEqual(requests[1].values(for: "ids").count, 50)
    }

    func testAlbumsByIdsSkipsTheRequestForAnEmptySelection() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let albums = try await makeClient().albums(byIds: [])

        XCTAssertTrue(albums.isEmpty)
        XCTAssertTrue(recorder.all.isEmpty, "Nothing to look up sends nothing")
    }

    /// The order the ids were asked in is the whole point: it is the order
    /// the backend picked queue extensions in, and the server answers an ids
    /// query in its own order. The stub answers reversed on purpose.
    func testTracksByIdsComeBackInTheRequestedOrder() async throws {
        URLProtocolStub.handler = { request in
            let ids = RecordedRequest(request).values(for: "ids")
            return (
                try emptyResponse(for: request, statusCode: 200),
                itemsPayload(ids.reversed().map { (id: $0, type: "Audio") })
            )
        }

        let tracks = try await makeClient().tracks(byIds: ["t1", "t2", "t3"])

        XCTAssertEqual(tracks.compactMap(\.id), ["t1", "t2", "t3"])
    }

    /// Ids the server does not know drop out without failing the batch — one
    /// dead entry should not cost a whole queue top-up.
    func testTracksByIdsDropIdsTheServerDoesNotKnow() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "t1", type: "Audio")]))
        }

        let tracks = try await makeClient().tracks(byIds: ["t1", "gone"])

        XCTAssertEqual(tracks.compactMap(\.id), ["t1"])
    }

    func testStreamURLIncludesPlaybackSessionAndCredentials() throws {
        let url = try makeClient().streamURL(
            itemId: "track-id",
            mediaSourceId: "source-id",
            playSessionId: "session-id"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = components.queryItems ?? []

        XCTAssertEqual(components.path, "/jellyfin/Audio/track-id/stream")
        XCTAssertEqual(query.last(where: { $0.name == "ApiKey" })?.value, "token")
        XCTAssertEqual(query.last(where: { $0.name == "deviceId" })?.value, "device-id")
        XCTAssertEqual(query.last(where: { $0.name == "mediaSourceId" })?.value, "source-id")
        XCTAssertEqual(query.last(where: { $0.name == "playSessionId" })?.value, "session-id")
    }

    func testLogoutReportsSessionEndedForRegularUsers() async throws {
        URLProtocolStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Sessions/Logout")
            XCTAssertEqual(request.httpMethod, "POST")
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 204,
                    httpVersion: nil,
                    headerFields: nil
                )
            )
            return (response, Data())
        }

        try await makeClient().logout()
    }

    // MARK: - Playlists & track resolution

    func testPlaylistPermissionUsesTheCurrentUsersEffectiveAccess() async throws {
        let userID = "0123456789abcdef0123456789abcdef"
        let client = makeClient().authenticated(with: .init(userId: userID, token: "token"))
        URLProtocolStub.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/jellyfin/Playlists/mix/Users/\(userID)")
            let json = #"{"UserId":"01234567-89AB-CDEF-0123-456789ABCDEF","CanEdit":true}"#
            return (try emptyResponse(for: request, statusCode: 200), Data(json.utf8))
        }

        let canEdit = try await client.canEditPlaylist(playlistId: "mix")
        XCTAssertTrue(canEdit)
    }

    func testPublicAccessOrIncompletePermissionDoesNotGrantEditing() async throws {
        let client = makeClient()
        for (status, json) in [(403, ""), (404, ""), (200, #"{"UserId":"user-id"}"#),
                               (200, #"{"UserId":"someone-else","CanEdit":true}"#)] {
            URLProtocolStub.handler = { request in
                (try emptyResponse(for: request, statusCode: status), Data(json.utf8))
            }
            let canEdit = try await client.canEditPlaylist(playlistId: "mix")
            XCTAssertFalse(canEdit)
        }
    }

    func testAddItemsToPlaylistSendsBatchedIdsForLargeSelections() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        let ids = (0 ..< 150).map { "track-\($0)" }
        try await makeClient().addItemsToPlaylist(playlistId: "playlist-id", itemIds: ids)

        let requests = recorder.all
        XCTAssertEqual(requests.count, 2, "150 items should be sent in two batches")
        XCTAssertEqual(Set(requests.map(\.path)), ["/jellyfin/Playlists/playlist-id/Items"])
        XCTAssertEqual(Set(requests.map(\.method)), ["POST"])
        XCTAssertEqual(requests.map { $0.values(for: "ids").count }, [100, 50])
        XCTAssertEqual(requests.flatMap { $0.values(for: "ids") }, ids)
        XCTAssertEqual(Set(requests.compactMap { $0.value(for: "userId") }), ["user-id"])
    }

    func testCreatePlaylistPostsAudioPlaylistThenAppendsRemainingItems() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.url?.path == "/jellyfin/Playlists" {
                return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Id":"new-playlist"}"#.utf8))
            }
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        let ids = (0 ..< 120).map { "track-\($0)" }
        let playlistId = try await makeClient().createPlaylist(name: "  Road Trip  ", itemIds: ids)

        XCTAssertEqual(playlistId, "new-playlist")
        let requests = recorder.all
        XCTAssertEqual(requests.count, 2)

        let creation = try XCTUnwrap(requests.first)
        XCTAssertEqual(creation.path, "/jellyfin/Playlists")
        XCTAssertEqual(creation.method, "POST")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: creation.body) as? [String: Any]
        )
        XCTAssertEqual(body["Name"] as? String, "  Road Trip  ")
        XCTAssertEqual(body["MediaType"] as? String, "Audio")
        XCTAssertEqual(body["UserId"] as? String, "user-id")
        XCTAssertEqual(body["Ids"] as? [String], Array(ids.prefix(100)))
        XCTAssertEqual(body["IsPublic"] as? Bool, false)

        let append = try XCTUnwrap(requests.last)
        XCTAssertEqual(append.path, "/jellyfin/Playlists/new-playlist/Items")
        XCTAssertEqual(append.values(for: "ids"), Array(ids.suffix(20)))
    }

    func testCreatePlaylistWithoutSeedItemsOmitsIdentifiers() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Id":"new-playlist"}"#.utf8))
        }

        _ = try await makeClient().createPlaylist(name: "Empty", itemIds: [], isPublic: true)

        let requests = recorder.all
        XCTAssertEqual(requests.count, 1, "An empty playlist needs no follow-up append")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try XCTUnwrap(requests.first).body) as? [String: Any]
        )
        XCTAssertNil(body["Ids"])
        XCTAssertEqual(body["IsPublic"] as? Bool, true)
    }

    func testDeletePlaylistSendsADeleteItemRequest() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        try await makeClient().deletePlaylist(playlistId: "party")

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Items/party")
        XCTAssertEqual(request.method, "DELETE")
    }

    func testTracksForAlbumRequestsChildAudioInDiscAndTrackOrder() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().tracks(for: TestFixtures.item(id: "album-id", type: .musicAlbum))

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.value(for: "parentId"), "album-id")
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertEqual(request.values(for: "sortBy"), ["ParentIndexNumber", "IndexNumber", "SortName"])
    }

    /// Artist queues group tracks by album, so the request must carry each
    /// album's disc/track order — sorting by album alone would play every
    /// album's tracks in name order.
    func testTracksForArtistRequestsAudioByArtistIdentifier() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().tracks(for: TestFixtures.item(id: "artist-id", type: .musicArtist))

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Items")
        XCTAssertEqual(request.values(for: "artistIds"), ["artist-id"])
        XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"])
        XCTAssertEqual(request.values(for: "sortBy"), ["Album", "ParentIndexNumber", "IndexNumber", "SortName"])
        XCTAssertNil(request.value(for: "parentId"))
    }

    func testTracksForPlaylistUsesPlaylistItemsEndpoint() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().tracks(for: TestFixtures.item(id: "playlist-id", type: .playlist))

        XCTAssertEqual(try XCTUnwrap(recorder.all.first).path, "/jellyfin/Playlists/playlist-id/Items")
    }

    func testTracksForSongResolvesToItselfWithoutARequest() async throws {
        URLProtocolStub.handler = { _ in
            XCTFail("A song should not need to be expanded")
            throw URLError(.badServerResponse)
        }

        let song = TestFixtures.item(id: "song-id", type: .audio)
        let tracks = try await makeClient().tracks(for: song)

        XCTAssertEqual(tracks.compactMap(\.id), ["song-id"])
    }

    // MARK: - Artwork URLs

    /// Artwork resolution walks a fallback chain: the item's own primary image,
    /// then its album's, then a tagless request for container types, then
    /// nothing. Getting this wrong shows blank tiles across the whole library.
    func testArtworkUsesTheItemsOwnPrimaryImageTagWhenPresent() throws {
        let track = BaseItemDto(
            albumID: "album-id",
            albumPrimaryImageTag: "album-tag",
            id: "track-id",
            imageTags: ["Primary": "track-tag"],
            type: .audio
        )

        let url = try XCTUnwrap(makeClient().artworkURL(for: track, size: 320))

        XCTAssertTrue(url.path.contains("/Items/track-id/Images/Primary"), url.path)
        XCTAssertEqual(queryValue(url, "tag"), "track-tag")
        XCTAssertEqual(queryValue(url, "maxWidth"), "320")
        XCTAssertEqual(queryValue(url, "maxHeight"), "320")
    }

    /// The zoom asks for the server's original: no size means no dimension
    /// caps on the request, while the fallback chain stays the same.
    func testArtworkWithNoSizeRequestsTheUncappedOriginal() throws {
        let track = BaseItemDto(
            albumID: "album-id",
            albumPrimaryImageTag: "album-tag",
            id: "track-id",
            imageTags: ["Primary": "track-tag"],
            type: .audio
        )

        let url = try XCTUnwrap(makeClient().artworkURL(for: track))

        XCTAssertTrue(url.path.contains("/Items/track-id/Images/Primary"), url.path)
        XCTAssertEqual(queryValue(url, "tag"), "track-tag")
        XCTAssertNil(queryValue(url, "maxWidth"))
        XCTAssertNil(queryValue(url, "maxHeight"))

        let album = BaseItemDto(id: "album-id", type: .musicAlbum)
        let albumURL = try XCTUnwrap(makeClient().artworkURL(for: album))
        XCTAssertNil(queryValue(albumURL, "maxWidth"))
        XCTAssertNil(queryValue(albumURL, "maxHeight"))
    }

    func testATrackWithoutItsOwnArtworkFallsBackToItsAlbum() throws {
        let track = BaseItemDto(
            albumID: "album-id",
            albumPrimaryImageTag: "album-tag",
            id: "track-id",
            type: .audio
        )

        let url = try XCTUnwrap(makeClient().artworkURL(for: track, size: 96))

        XCTAssertTrue(url.path.contains("/Items/album-id/Images/Primary"), url.path)
        XCTAssertEqual(queryValue(url, "tag"), "album-tag")
    }

    func testContainerTypesStillGetATaglessArtworkRequest() throws {
        for type in [ItemType.musicAlbum, .musicArtist, .playlist, .genre, .musicGenre] {
            let item = BaseItemDto(id: "container-id", type: type)

            let url = try XCTUnwrap(
                makeClient().artworkURL(for: item, size: 500),
                "\(type) should still request artwork"
            )

            XCTAssertTrue(url.path.contains("/Items/container-id/Images/Primary"), url.path)
            XCTAssertNil(queryValue(url, "tag"))
        }
    }

    /// A track with no artwork anywhere must resolve to nil so the view draws
    /// its placeholder instead of firing a request that 404s.
    func testATrackWithNoArtworkAnywhereResolvesToNil() {
        let track = BaseItemDto(id: "track-id", type: .audio)

        XCTAssertNil(makeClient().artworkURL(for: track, size: 96))
    }

    /// Artwork URLs leave the app — Siri and Shortcuts are handed them to draw
    /// results — so they must not carry the access token. Jellyfin serves item
    /// images without authentication, so the image loader does not need it.
    func testArtworkURLDoesNotCarryTheAccessToken() throws {
        let album = BaseItemDto(id: "album-id", type: .musicAlbum)
        let client = TestFixtures.stubbedClient(token: "s3cret-token")

        let url = try XCTUnwrap(client.artworkURL(for: album, size: 320))

        XCTAssertNil(queryValue(url, "ApiKey"))
        XCTAssertFalse(url.absoluteString.contains("s3cret-token"), url.absoluteString)
    }

    func testArtworkForAnItemWithoutAnIdentifierIsNil() {
        XCTAssertNil(makeClient().artworkURL(itemId: nil))
    }

    // MARK: - Failure paths

    func testStreamURLRequiresAnItemIdentifier() {
        XCTAssertThrowsError(
            try makeClient().streamURL(itemId: nil, mediaSourceId: "source-id")
        ) { error in
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    func testRequestsWithoutCredentialsFailBeforeReachingTheNetwork() async {
        URLProtocolStub.handler = { _ in
            XCTFail("An unauthenticated client must not send a request")
            throw URLError(.badServerResponse)
        }
        let anonymous = JellyfinService(
            baseURL: URL(string: "https://example.com/jellyfin")!,
            deviceInfo: TestFixtures.deviceInfo
        )

        do {
            _ = try await anonymous.getItems()
            XCTFail("Expected a not-authenticated error")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .notAuthenticated)
        }
    }

    func testAddingItemsToPlaylistRejectsAnEmptySelection() async {
        do {
            try await makeClient().addItemsToPlaylist(playlistId: "playlist-id", itemIds: [])
            XCTFail("Expected an empty selection to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    func testRemoveFromPlaylistDeletesEntryIds() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        try await makeClient().removeFromPlaylist(playlistId: "playlist-id", entryIds: ["entry-1", "entry-2"])

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.path, "/jellyfin/Playlists/playlist-id/Items")
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.values(for: "entryIds"), ["entry-1", "entry-2"])
    }

    func testRemoveFromPlaylistRejectsAnEmptySelection() async {
        do {
            try await makeClient().removeFromPlaylist(playlistId: "playlist-id", entryIds: [])
            XCTFail("Expected an empty selection to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    func testPlaylistItemsRequiresAPlaylistIdentifier() async {
        do {
            _ = try await makeClient().getPlaylistItems(playlistId: nil)
            XCTFail("Expected a missing playlist id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    func testResolvingTracksForAnItemWithoutAnIdentifierFails() async {
        do {
            _ = try await makeClient().tracks(for: BaseItemDto(type: .musicAlbum))
            XCTFail("Expected a missing item id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    /// A batch that lands exactly on the limit must go out as one request, not
    /// two (one of them empty).
    func testAnExactlyFullBatchIsSentAsASingleRequest() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        let ids = (0 ..< 100).map { "track-\($0)" }
        try await makeClient().addItemsToPlaylist(playlistId: "playlist-id", itemIds: ids)

        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(recorder.all.first?.values(for: "ids"), ids)
    }

    /// `/Genres` returns `Genre` while `/MusicGenres` returns `MusicGenre`, so
    /// both kinds have to take the genre branch rather than being browsed as
    /// a parent folder.
    func testTracksForAGenreRequestsAudioByGenreIdentifier() async throws {
        for type in [ItemType.genre, .musicGenre] {
            let recorder = RequestRecorder()
            URLProtocolStub.handler = { request in
                recorder.record(request)
                return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
            }

            _ = try await makeClient().tracks(for: TestFixtures.item(id: "genre-id", type: type))

            let request = try XCTUnwrap(recorder.all.first)
            XCTAssertEqual(request.values(for: "genreIds"), ["genre-id"], "\(type)")
            XCTAssertEqual(request.values(for: "includeItemTypes"), ["Audio"], "\(type)")
            XCTAssertEqual(request.values(for: "sortBy"), ["Album", "ParentIndexNumber", "IndexNumber", "SortName"], "\(type)")
            XCTAssertNil(request.value(for: "parentId"), "\(type) is a filter, not a parent")
        }
    }

    func testGenreLookupPassesTheSearchTermToTheGenresEndpoint() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().getGenres(searchTerm: "shoegaze", limit: 10)

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Genres")
        XCTAssertEqual(request.value(for: "searchTerm"), "shoegaze")
        XCTAssertEqual(request.value(for: "limit"), "10")
    }

    /// The name-based genre filter is a separate parameter from `genreIds`;
    /// sending both would narrow to items matching each, not either.
    func testItemQueryPassesGenreNamesSeparatelyFromIdentifiers() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        _ = try await makeClient().getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            genres: ["Shoegaze"]
        )

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.values(for: "genres"), ["Shoegaze"])
        XCTAssertTrue(request.values(for: "genreIds").isEmpty)
    }

    func testMarkingAndUnmarkingAFavouriteUseTheMatchingVerbs() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            // The endpoint answers with the item's updated user data.
            return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Key":"track-id","IsFavorite":true}"#.utf8))
        }

        try await makeClient().setFavourite(itemId: "track-id", isFavorite: true)
        try await makeClient().setFavourite(itemId: "track-id", isFavorite: false)

        XCTAssertEqual(recorder.all.map(\.method), ["POST", "DELETE"])
        XCTAssertEqual(
            Set(recorder.all.map(\.path)),
            ["/jellyfin/UserFavoriteItems/track-id"]
        )
    }

    func testSettingAFavouriteRequiresAnItemIdentifier() async {
        do {
            try await makeClient().setFavourite(itemId: nil, isFavorite: true)
            XCTFail("Expected a missing item id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    // MARK: - Lyrics

    func testLyricsRequestsTheAudioLyricsEndpoint() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (
                try emptyResponse(for: request, statusCode: 200),
                Data(#"{"Lyrics":[{"Cues":null,"Start":0,"Text":"Line one"},{"Cues":null,"Start":1000,"Text":"Line two"}],"Metadata":{"Artist":"Artist","Title":"Song"}}"#.utf8)
            )
        }

        let lyrics = try await makeClient().lyrics(for: TestFixtures.item(id: "song-id", type: .audio))

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(request.path, "/jellyfin/Audio/song-id/Lyrics")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(lyrics?.lyrics?.count, 2)
    }

    func testLyricsRequiresAnItemIdentifier() async {
        do {
            _ = try await makeClient().lyrics(for: BaseItemDto(type: .audio))
            XCTFail("Expected a missing item id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    /// The server answers "no lyrics for this item" with a 404, which must
    /// read as nothing to show rather than a failure to report.
    func testLyricsAreNilWhenTheServerHasNone() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 404), Data())
        }

        let lyrics = try await makeClient().lyrics(for: TestFixtures.item(id: "song-id", type: .audio))

        XCTAssertNil(lyrics)
    }

    func testLyricsFailuresOtherThanNotFoundStillThrow() async {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 500), Data())
        }

        do {
            _ = try await makeClient().lyrics(for: TestFixtures.item(id: "song-id", type: .audio))
            XCTFail("Expected a server error to be reported")
        } catch {}
    }

    // MARK: - Item lookup

    /// The bug this guards: a deleted item answered 404 and the lookup threw,
    /// so every "missing item" fallback — default playback falling back to the
    /// favourites shuffle, Siri's "no longer available" — was unreachable.
    func testItemLookupIsNilWhenTheServerNoLongerHasTheItem() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 404), Data())
        }

        let item = try await makeClient().item(byId: "deleted-id")

        XCTAssertNil(item)
    }

    func testItemLookupFailuresOtherThanNotFoundStillThrow() async {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 500), Data())
        }

        do {
            _ = try await makeClient().item(byId: "song-id")
            XCTFail("Expected a server error to be reported")
        } catch {}
    }

    /// An item this user may not see — another user's private playlist — is
    /// answered with 403 by some servers, and must read the same as a missing
    /// item rather than a failure to report.
    func testItemLookupIsNilWhenTheServerForbidsTheItem() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 403), Data())
        }

        let item = try await makeClient().item(byId: "private-id")

        XCTAssertNil(item)
    }

    // MARK: - Playlist reordering

    func testMoveItemInPlaylistPostsASingleMoveRequest() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 204), Data())
        }

        try await makeClient().moveItemInPlaylist(playlistId: "playlist-id", entryId: "entry-1", to: 2)

        let request = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(request.path, "/jellyfin/Playlists/playlist-id/Items/entry-1/Move/2")
        XCTAssertEqual(request.method, "POST")
    }

    func testMoveItemInPlaylistRejectsMissingIdentifiers() async {
        do {
            try await makeClient().moveItemInPlaylist(playlistId: nil, entryId: "entry-1", to: 2)
            XCTFail("Expected a missing playlist id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
        do {
            try await makeClient().moveItemInPlaylist(playlistId: "playlist-id", entryId: "", to: 2)
            XCTFail("Expected an empty entry id to be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .missingItemIdentifier)
        }
    }

    /// Playlist entries: distinct track ids (their row keys) carrying the
    /// distinct entry ids the move endpoint takes.
    private func playlistTracks(_ ids: [String]) -> [BaseItemDto] {
        ids.map { id in
            var item = TestFixtures.item(id: id)
            item.playlistItemID = "entry-\(id)"
            return item
        }
    }

    @MainActor func testDraggingOneTrackToTheEndIsASingleMove() {
        let ops = TrackListDetail.movePlan(
            from: playlistTracks(["A", "B", "C", "D"]),
            to: playlistTracks(["B", "C", "D", "A"])
        )

        XCTAssertEqual(ops, [.init(entryId: "entry-A", index: 3)])
    }

    @MainActor func testDraggingOneTrackToTheTopIsASingleMove() {
        let ops = TrackListDetail.movePlan(
            from: playlistTracks(["A", "B", "C", "D", "E"]),
            to: playlistTracks(["E", "A", "B", "C", "D"])
        )

        XCTAssertEqual(ops, [.init(entryId: "entry-E", index: 0)])
    }

    @MainActor func testABatchDragIsReplayedAsSequentialSingleMoves() {
        // B and C dragged to the end — no single move expresses that.
        let ops = TrackListDetail.movePlan(
            from: playlistTracks(["A", "B", "C", "D", "E"]),
            to: playlistTracks(["A", "D", "E", "B", "C"])
        )

        XCTAssertEqual(ops, [
            .init(entryId: "entry-D", index: 1),
            .init(entryId: "entry-E", index: 2),
        ])
    }

    @MainActor func testAnInterleavedDragMovesEachDisplacedEntryOnce() {
        // A, C and E dragged to the end, leaving B, D, F in front.
        let ops = TrackListDetail.movePlan(
            from: playlistTracks(["A", "B", "C", "D", "E", "F"]),
            to: playlistTracks(["B", "D", "F", "A", "C", "E"])
        )

        XCTAssertEqual(ops.map(\.entryId), ["entry-B", "entry-D", "entry-F"])
        XCTAssertEqual(ops.map(\.index), [0, 1, 2])
    }

    @MainActor func testAPlaylistContainingTheSameSongTwiceIsMovedByEntry() {
        // Track ids are not unique in a playlist — the same song can sit in
        // it twice — so a drag must be matched by the rows' distinct entry
        // ids, or the plan can move the other instance of the song.
        func entry(_ trackId: String, _ entryId: String) -> BaseItemDto {
            var item = TestFixtures.item(id: trackId)
            item.playlistItemID = entryId
            return item
        }
        // The first instance of "A" is dragged to the end.
        let before = [entry("A", "e1"), entry("B", "e2"), entry("A", "e3"), entry("C", "e4")]
        let after = [entry("B", "e2"), entry("A", "e3"), entry("C", "e4"), entry("A", "e1")]

        let ops = TrackListDetail.movePlan(from: before, to: after)

        XCTAssertEqual(ops, [.init(entryId: "e1", index: 3)])
    }

    @MainActor func testIdenticalOrdersNeedNoMoves() {
        let order = playlistTracks(["A", "B", "C"])
        XCTAssertTrue(TrackListDetail.movePlan(from: order, to: order).isEmpty)
    }

    @MainActor func testMismatchedLengthsProduceNoMoves() {
        let ops = TrackListDetail.movePlan(
            from: playlistTracks(["A", "B", "C", "D"]),
            to: playlistTracks(["A", "B", "C"])
        )

        XCTAssertTrue(ops.isEmpty)
    }

    /// Whatever the drag, replaying the plan must land on exactly the intended
    /// order — each request is issued against the arrangement the previous one
    /// left behind, so a plan that assumes any other sequence diverges.
    @MainActor func testEveryPlanConvergesOnTheIntendedOrder() {
        let drags: [(before: [String], after: [String])] = [
            (["A", "B", "C", "D"], ["B", "C", "D", "A"]),
            (["A", "B", "C", "D", "E"], ["E", "A", "B", "C", "D"]),
            (["A", "B", "C", "D", "E"], ["A", "D", "E", "B", "C"]),
            (["A", "B", "C", "D", "E", "F"], ["B", "D", "F", "A", "C", "E"]),
            (["A", "B", "C", "D", "E", "F"], ["F", "E", "A", "B", "C", "D"]),
            (["A", "B", "C", "D", "E", "F", "G"], ["A", "B", "F", "E", "D", "C", "G"]),
        ]

        for drag in drags {
            let before = playlistTracks(drag.before)
            let after = playlistTracks(drag.after)

            // Server semantics: a move removes the entry from wherever it sits
            // and inserts it at the raw target index.
            var simulation = before
            for op in TrackListDetail.movePlan(from: before, to: after) {
                guard let index = simulation.firstIndex(where: { $0.playlistItemID == op.entryId }) else {
                    XCTFail("A move targets an entry that is not in the list: \(op.entryId)")
                    return
                }
                let entry = simulation.remove(at: index)
                simulation.insert(entry, at: op.index)
            }

            XCTAssertEqual(
                simulation.map(\.playlistItemID),
                after.map(\.playlistItemID),
                "Replaying the plan for \(drag.before) → \(drag.after) diverged"
            )
        }
    }

    // MARK: - Reorder drops

    /// Playlist entries for a drop test: entry ids matching their track ids.
    private func playlistEntries(_ ids: [String]) -> [TrackEntry] {
        ids.map { id in
            var item = TestFixtures.item(id: id)
            item.playlistItemID = id
            return TrackEntry(id: id, item: item)!
        }
    }

    @MainActor func testADropToTheEndAppendsTheDraggedEntries() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b", "c"]), moving: ["a"], to: .end)
        XCTAssertEqual(result.map(\.id), ["b", "c", "a"])
    }

    @MainActor func testADropBeforeAnAnchorInsertsTheDraggedEntriesThere() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b", "c", "d"]), moving: ["d"], to: .before("a"))
        XCTAssertEqual(result.map(\.id), ["d", "a", "b", "c"])
    }

    @MainActor func testAMultiDragReinsertsInDragOrderNotListOrder() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b", "c", "d"]), moving: ["c", "a"], to: .end)
        XCTAssertEqual(result.map(\.id), ["b", "d", "c", "a"])
    }

    @MainActor func testAMultiDropInTheMiddleKeepsTheUndraggedEntriesAroundIt() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b", "c", "d", "e"]), moving: ["a", "e"], to: .before("c"))
        XCTAssertEqual(result.map(\.id), ["b", "a", "e", "c", "d"])
    }

    @MainActor func testADropWithAMissingAnchorAppendsInstead() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b"]), moving: ["a"], to: .before("missing"))
        XCTAssertEqual(result.map(\.id), ["b", "a"])
    }

    @MainActor func testADropWithoutSourcesLeavesTheListUnchanged() {
        let result = TrackListDetail.reordered(playlistEntries(["a", "b"]), moving: [], to: .end)
        XCTAssertEqual(result.map(\.id), ["a", "b"])
    }

    /// A drop is applied locally through `reordered` and replayed on the
    /// server through the move plan; the two must land on the same
    /// arrangement or the reload after the replay would undo the drop.
    @MainActor func testADropReplayedOnTheServerConvergesOnTheLocalResult() {
        let before = playlistEntries(["a", "b", "c", "d", "e"])
        let after = TrackListDetail.reordered(before, moving: ["e", "a"], to: .before("c"))

        var simulation = before
        for op in TrackListDetail.movePlan(from: before.map(\.item), to: after.map(\.item)) {
            guard let index = simulation.firstIndex(where: { $0.item.playlistItemID == op.entryId }) else {
                XCTFail("A move targets an entry that is not in the list: \(op.entryId)")
                return
            }
            let entry = simulation.remove(at: index)
            simulation.insert(entry, at: op.index)
        }

        XCTAssertEqual(simulation.map(\.id), after.map(\.id))
    }

    // MARK: - Keyboard selection extension

    #if os(macOS)
    @MainActor func testShiftDownExtendsTheSelectionTowardTheEnd() {
        let ids = ["a", "b", "c", "d", "e"]
        let step = ShiftArrowSelection.extensionStep(ids: ids, anchor: 1, lead: 1, step: 1)

        XCTAssertEqual(step?.lead, 2)
        XCTAssertEqual(step?.selection, Set(["b", "c"]))
    }

    @MainActor func testShiftUpShrinksAnExtendedRangeInsteadOfGrowingASecondOne() {
        // Extended down to "d" already; shift-up walks the lead back up.
        let ids = ["a", "b", "c", "d", "e"]
        let step = ShiftArrowSelection.extensionStep(ids: ids, anchor: 1, lead: 3, step: -1)

        XCTAssertEqual(step?.lead, 2)
        XCTAssertEqual(step?.selection, Set(["b", "c"]))
    }

    @MainActor func testShiftUpPastTheAnchorSpansUpward() {
        let ids = ["a", "b", "c"]
        let step = ShiftArrowSelection.extensionStep(ids: ids, anchor: 2, lead: 2, step: -1)

        XCTAssertEqual(step?.lead, 1)
        XCTAssertEqual(step?.selection, Set(["b", "c"]))
    }

    @MainActor func testTheLeadClampsAtBothEndsOfTheList() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(ShiftArrowSelection.extensionStep(ids: ids, anchor: 1, lead: 2, step: 1)?.lead, 2)
        XCTAssertEqual(ShiftArrowSelection.extensionStep(ids: ids, anchor: 1, lead: 0, step: -1)?.lead, 0)
    }

    @MainActor func testExtensionRejectsPositionsThatDoNotNameRows() {
        XCTAssertNil(ShiftArrowSelection.extensionStep(ids: [], anchor: 0, lead: 0, step: 1))
        XCTAssertNil(ShiftArrowSelection.extensionStep(ids: ["a"], anchor: 1, lead: 0, step: 1))
        XCTAssertNil(ShiftArrowSelection.extensionStep(ids: ["a"], anchor: 0, lead: 1, step: 1))
    }
    #endif

    private func queryValue(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .last { $0.name == name }?
            .value
    }

    private func makeClient() -> JellyfinService {
        TestFixtures.stubbedClient()
    }
}
