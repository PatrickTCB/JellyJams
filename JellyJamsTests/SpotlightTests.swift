#if !os(tvOS)
import CoreSpotlight
import UniformTypeIdentifiers
import XCTest
@testable import JellyJams

/// Keep the test host out of the user's Spotlight index. A new writer over
/// the same index simulates a relaunch, even when Jellyfin stays offline.
private actor TestSpotlightIndex: SpotlightIndex {
    var items: [SpotlightItem.ID: SpotlightItem] = [:]
    var writes: [[SpotlightItem]] = []
    var clears = 0

    func inventory() -> SpotlightInventory {
        items.mapValues { .stored(favourite: $0.isFavourite, version: $0.version) }
    }

    func index(_ items: [SpotlightItem]) {
        writes.append(items)
        for item in items { self.items[item.id] = item }
    }

    func delete(_ ids: Set<SpotlightItem.ID>) {
        for id in ids { items[id] = nil }
    }

    func clear() {
        clears += 1
        items.removeAll()
    }
}

@MainActor
final class SpotlightTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let suite = "SpotlightTests.\(UUID())"
    private let index = TestSpotlightIndex()
    private var downloads: DownloadStore!
    private var pins: PinnedItemsStore!

    override func setUp() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        downloads = DownloadStore(directory: directory, session: URLSession(configuration: configuration))
        pins = PinnedItemsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        pins.configure(accountKey: "account")
    }

    override func tearDown() async throws {
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        downloads = nil
        pins = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func selection(
        _ favourites: SpotlightSelection.Favourites = [:],
        removals: Set<String> = [], account: String = "account", serverId: String = "server-id"
    ) -> SpotlightSelection {
        SpotlightSelection(
            account: account, serverId: serverId, downloads: downloads,
            pins: pins.entries, favourites: favourites, removals: removals
        )
    }

    private func saveSong() {
        let song = BaseItemDto(
            album: "At the River", albumArtist: "The Band", albumArtists: [NameIDPair(id: "artist", name: "The Band")],
            albumID: "album", albumPrimaryImageTag: "art", artists: ["Guest"], genres: ["Jazz"],
            id: "song", indexNumber: 5, name: "High Water", productionYear: 1992, runTimeTicks: 1_200_000_000, type: .audio
        )
        downloads.entries["song"] = DownloadStore.Entry(
            track: song, filename: "audio.flac", order: 1, sources: ["playlist"], artistKeys: ["artist"]
        )
        downloads.artworkEntries["album|art"] = DownloadStore.ArtworkEntry(
            filename: "cover.jpg", ownerItemID: "album", imageTag: "art", requiredBy: ["song"]
        )
    }

    func testDownloadsIncludeEachSongAndItsBrowsableGroupsWithLocalArtwork() throws {
        saveSong()
        downloads.playlists["playlist"] = DownloadStore.PlaylistRecord(
            id: "playlist", title: "On the road", trackIDs: ["song"], coverTag: nil, totalSongs: 1
        )
        let items = selection().items()
        XCTAssertEqual(Set(items.values.map(\.title)), ["The Band", "At the River", "High Water", "On the road"])
        XCTAssertTrue(items.values.allSatisfy(\.isDownloaded))
        let song = try XCTUnwrap(items.values.first { $0.id.kind == .song }).searchableItem()
        XCTAssertEqual(song.attributeSet.contentType, UTType.audio.identifier)
        XCTAssertEqual(song.attributeSet.title, "High Water")
        XCTAssertEqual(song.attributeSet.artist, "Guest")
        XCTAssertEqual(song.attributeSet.album, "At the River")
        XCTAssertEqual(song.attributeSet.musicalGenre, "Jazz")
        XCTAssertEqual(song.attributeSet.duration, 120)
        XCTAssertEqual(song.attributeSet.audioTrackNumber, 5)
        XCTAssertEqual(song.attributeSet.thumbnailURL, downloads.artworkDirectory.appending(path: "cover.jpg"))
        // Every result carries the link that opens it; a song asks for
        // playback, having no detail page.
        XCTAssertEqual(song.attributeSet.contentURL, URL(string: "jellyjams://server-id/song?startplayback=true"))
        let album = try XCTUnwrap(items.values.first { $0.id.kind == .album }).searchableItem()
        XCTAssertEqual(album.attributeSet.contentURL, URL(string: "jellyjams://server-id/album"))
        XCTAssertNil(song.attributeSet.url)
        XCTAssertEqual(song.expirationDate, .distantFuture)
    }

    func testUnresolvedPinUsesStoredTitleAndMissingPinDisappears() async throws {
        let artist = TestFixtures.item(id: "artist", name: "Duo: Live", type: .musicArtist)
        pins.pin(artist, kind: .artist)
        pins.configure(accountKey: nil)
        pins.configure(accountKey: "account")
        XCTAssertEqual(selection().items().values.first?.title, "Duo: Live")
        URLProtocolStub.handler = { (try emptyResponse(for: $0, statusCode: 200), emptyItemsPayload) }
        await pins.refresh(using: TestFixtures.stubbedRepository())
        XCTAssertTrue(selection().items().isEmpty)
        XCTAssertTrue(pins.contains(artist), "Removing a search result doesn't delete a pin")
    }

    func testIdentifiersSeparateAccountsAndKindsAndRoundTripNames() throws {
        let album = TestFixtures.item(id: "Live: 2026 / 東京", type: .musicAlbum)
        let artist = TestFixtures.item(id: "Live: 2026 / 東京", type: .musicArtist)
        let first = try XCTUnwrap(SpotlightItem.ID(item: album, account: "first"))
        XCTAssertEqual(SpotlightItem.ID(identifier: first.identifier), first)
        XCTAssertNotEqual(first, SpotlightItem.ID(item: album, account: "second"))
        XCTAssertNotEqual(first, SpotlightItem.ID(item: artist, account: "first"))
        XCTAssertNil(SpotlightItem.ID(identifier: "first:album:"))
        XCTAssertNil(SpotlightItem.ID(identifier: "first:video:abc"))
        XCTAssertNil(SpotlightItem(TestFixtures.item(id: "", type: .musicAlbum), account: "first"))
        XCTAssertNil(SpotlightItem(TestFixtures.item(id: "genre", type: .musicGenre), account: "first"))
    }

    func testOverlapsKeepOneResultUntilItsLastSourceIsGone() async throws {
        saveSong()
        let album = TestFixtures.item(id: "album", name: "At the River", type: .musicAlbum)
        pins.pin(album, kind: .album)
        let favourite = try XCTUnwrap(SpotlightItem(album, account: "account"))
        var writer = SpotlightWriter(index: index)
        try await writer.update(selection([.album: [favourite]]))
        try await writer.update(selection([.album: [favourite]]))
        let firstWrites = await index.writes
        XCTAssertEqual(firstWrites.map(\.count), [3], "The second pass shouldn't rewrite unchanged records")
        pins.unpin(album)
        downloads.removeAll()
        try await writer.update(selection([.album: [favourite]]))
        let remaining = await index.items
        XCTAssertEqual(Set(remaining.keys), [favourite.id])
        XCTAssertEqual(remaining[favourite.id]?.isDownloaded, false)
        XCTAssertNil(remaining[favourite.id]?.thumbnailURL)
        try await writer.update(selection([.album: []]))
        let empty = await index.items.isEmpty
        XCTAssertTrue(empty)
    }

    func testRelaunchAndReindexOnlyWriteChangedOrRequestedResults() async throws {
        saveSong()
        var writer = SpotlightWriter(index: index)
        try await writer.update(selection())
        writer = SpotlightWriter(index: index)
        try await writer.update(selection())
        downloads.entries["song"]?.track.name = "Updated song"
        try await writer.update(selection())
        let artist = try XCTUnwrap(selection().items().keys.first { $0.kind == .artist })
        try await writer.update(selection(), reindex: [artist])
        try await writer.update(selection(), reindex: nil)
        let writes = await index.writes
        XCTAssertEqual(writes.map(\.count), [3, 1, 1, 3])
        XCTAssertEqual(writes.dropFirst().first?.first?.title, "Updated song")
        XCTAssertEqual(writes.dropFirst(2).first?.first?.id, artist)
    }

    func testOfflineRelaunchPreservesOnlyThisAccountsUnconfirmedFavourites() async throws {
        let album = try XCTUnwrap(SpotlightItem(TestFixtures.item(id: "album", type: .musicAlbum), account: "account"))
        let artist = try XCTUnwrap(SpotlightItem(TestFixtures.item(id: "artist", type: .musicArtist), account: "account"))
        var writer = SpotlightWriter(index: index)
        saveSong()
        try await writer.update(selection([.album: [album], .artist: [artist]]))
        downloads.removeAll()
        writer = SpotlightWriter(index: index)
        try await writer.update(selection())
        let offline = await index.inventory()
        XCTAssertEqual(Set(offline.keys), [album.id, artist.id])
        try await writer.update(selection(removals: ["artist"]))
        let removed = await index.inventory()
        XCTAssertEqual(Set(removed.keys), [album.id])
        try await writer.update(selection(account: "another"))
        let other = await index.inventory()
        XCTAssertTrue(other.isEmpty)
    }

    func testReindexRequestForOfflineFavouriteIsHonouredWhenMetadataReturns() async throws {
        let album = try XCTUnwrap(SpotlightItem(TestFixtures.item(id: "album", type: .musicAlbum), account: "account"))
        var writer = SpotlightWriter(index: index)
        try await writer.update(selection([.album: [album]]))
        writer = SpotlightWriter(index: index)
        try await writer.update(selection())
        await index.delete([album.id])
        try await writer.update(selection(), reindex: [album.id])
        try await writer.update(selection([.album: [album]]))
        let restored = await index.items[album.id]
        XCTAssertEqual(restored?.title, album.title)
    }

    func testServerReadsOnlyPagedFavouriteCollectionsAndNeverExpandsThem() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let query = RecordedRequest(request)
            let type = try XCTUnwrap(query.value(for: "includeItemTypes"))
            let start = try XCTUnwrap(query.value(for: "startIndex"))
            // A server-side cap of one row, even though the request allows more.
            let payload = #"{"Items":[{"Type":"\#(type)","Id":"id-\#(start)","Name":"A"}],"TotalRecordCount":2,"StartIndex":\#(start)}"#
            return (try emptyResponse(for: request, statusCode: 200), Data(payload.utf8))
        }
        let library = TestFixtures.stubbedRepository()
        for kind in [SpotlightItem.Kind.album, .artist, .playlist, .song] {
            let items = try await SpotlightSelection.loadFavourites(kind, account: "account", library: library)
            XCTAssertEqual(items.map(\.id.itemID), kind == .song ? [] : ["id-0", "id-1"])
        }
        XCTAssertEqual(recorder.all.count, 6)
        for request in recorder.all {
            XCTAssertEqual(request.path, "/jellyfin/Items")
            XCTAssertEqual(request.values(for: "filters"), ["IsFavorite"])
            let type = try XCTUnwrap(request.value(for: "includeItemTypes"))
            XCTAssertTrue(["MusicAlbum", "MusicArtist", "Playlist"].contains(type))
            if type == "Playlist" { XCTAssertEqual(request.values(for: "mediaTypes"), ["Audio"]) }
        }
    }

    func testIgnoresUnexpectedSongsAndNonFavouritesInServerAnswer() async throws {
        URLProtocolStub.handler = { request in
            let json = #"""
            {"Items":[
                {"Id":"song","Type":"Audio","Name":"Favourited song","UserData":{"Key":"song","IsFavorite":true}},
                {"Id":"other","Type":"MusicAlbum","Name":"Other","UserData":{"Key":"other","IsFavorite":false}},
                {"Id":"album","Type":"MusicAlbum","Name":"My album","UserData":{"Key":"album","IsFavorite":true}}
            ],"TotalRecordCount":3}
            """#
            return (try emptyResponse(for: request, statusCode: 200), Data(json.utf8))
        }
        let items = try await SpotlightSelection.loadFavourites(.album, account: "account", library: TestFixtures.stubbedRepository())
        XCTAssertEqual(items.map(\.title), ["My album"])
    }

    func testRepeatedServerPageStopsWithoutPublishingAPartialList() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let page = #"{"Items":[{"Type":"MusicAlbum","Name":"First","Id":"1"}],"TotalRecordCount":3}"#
            return (try emptyResponse(for: request, statusCode: 200), Data(page.utf8))
        }
        do {
            _ = try await SpotlightSelection.loadFavourites(.album, account: "account", library: TestFixtures.stubbedRepository())
            XCTFail("Expected a repeated page to invalidate the refresh")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertEqual(recorder.all.count, 2)
    }

    // MARK: - Session and continuation

    private func restoredSession() throws -> SessionStore {
        let userKey = "jellyjams.currentUser"
        let savedUser = UserDefaults.standard.data(forKey: userKey)
        let user = SessionStore.StoredUser(
            id: UUID().uuidString, name: "Spotlight", serverURL: URL(string: "https://example.com/jellyfin")!,
            serverId: "server-id"
        )
        try Keychain.set("test-token", account: user.id)
        addTeardownBlock {
            try? Keychain.delete(account: user.id)
            UserDefaults.standard.set(savedUser, forKey: userKey)
        }
        UserDefaults.standard.set(try JSONEncoder().encode(user), forKey: userKey)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let session = SessionStore(sessionConfiguration: configuration)
        session.restore()
        XCTAssertTrue(session.isSignedIn)
        return session
    }

    private func expectResults(_ ids: Set<String>, file: StaticString = #filePath, line: UInt = #line) async {
        _ = await awaitEventually { await Set(self.index.items.keys.map(\.itemID)) == ids }
        let actual = await index.items
        XCTAssertEqual(Set(actual.keys.map(\.itemID)), ids, file: file, line: line)
    }

    func testSessionTracksPinsDownloadsAndFavouriteRemovalsWithoutRefetching() async throws {
        let session = try restoredSession()
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let type = try XCTUnwrap(RecordedRequest(request).value(for: "includeItemTypes"))
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("fav-" + type, type)]))
        }
        let favourites = FavouriteStore()
        favourites.configure(client: session.client)
        let indexer = SpotlightIndexer(
            session: session, downloads: downloads, pins: pins, favourites: favourites,
            cache: LibraryCache(), index: index, delay: .milliseconds(10)
        )
        defer { withExtendedLifetime(indexer) {} }

        await expectResults(["fav-MusicAlbum", "fav-MusicArtist", "fav-Playlist"])
        saveSong()
        let pin = TestFixtures.item(id: "pin", type: .musicArtist)
        pins.pin(pin, kind: .artist)
        favourites.apply(UserDataChanges([.init(isFavorite: false, key: "fav-MusicAlbum")]))
        await expectResults(["fav-MusicArtist", "fav-Playlist", "song", "album", "artist", "pin"])
        pins.unpin(pin)
        downloads.removeAll()
        await expectResults(["fav-MusicArtist", "fav-Playlist"])
        XCTAssertEqual(recorder.all.count, 3)

        let user = try XCTUnwrap(session.currentUser)
        session.userDeleted(user.id, from: try XCTUnwrap(session.client))
        await expectResults([])
        let clears = await index.clears
        XCTAssertGreaterThanOrEqual(clears, 1)
    }

    func testFailedPageKeepsPreviousFavouritesWhileOtherKindsRefresh() async throws {
        let session = try restoredSession()
        URLProtocolStub.handler = { request in
            let type = try XCTUnwrap(RecordedRequest(request).value(for: "includeItemTypes"))
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([("fav-" + type, type)]))
        }
        let cache = LibraryCache()
        let indexer = SpotlightIndexer(
            session: session, downloads: downloads, pins: pins, favourites: FavouriteStore(),
            cache: cache, index: index, delay: .milliseconds(10)
        )
        defer { withExtendedLifetime(indexer) {} }
        await expectResults(["fav-MusicAlbum", "fav-MusicArtist", "fav-Playlist"])
        URLProtocolStub.handler = { request in
            let query = RecordedRequest(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            if query.value(for: "includeItemTypes") == "MusicAlbum" {
                if query.value(for: "startIndex") != "0" { throw URLError(.timedOut) }
                let page = #"{"Items":[{"Type":"MusicAlbum","Name":"New","Id":"new"}],"TotalRecordCount":2}"#
                return (response, Data(page.utf8))
            }
            return (response, emptyItemsPayload)
        }
        _ = cache.invalidate()
        await expectResults(["fav-MusicAlbum"])
    }

    func testConfirmedCollectionWritesUpdateSpotlightButSongsAndFailedWritesDoNot() async throws {
        let session = try restoredSession()
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let query = RecordedRequest(request)
            if query.path.contains("/UserFavoriteItems/") {
                let status = query.path.hasSuffix("/failed") ? 500 : 200
                return (try emptyResponse(for: request, statusCode: status), Data(#"{"Key":"k"}"#.utf8))
            }
            let type = try XCTUnwrap(query.value(for: "includeItemTypes"))
            let added = recorder.count(forPath: "/jellyfin/UserFavoriteItems/album") == 1
            let result = type == "MusicAlbum" && added ? itemsPayload([("album", type)]) : emptyItemsPayload
            return (try emptyResponse(for: request, statusCode: 200), result)
        }
        let favourites = FavouriteStore()
        favourites.configure(client: session.client)
        let indexer = SpotlightIndexer(
            session: session, downloads: downloads, pins: pins, favourites: favourites,
            cache: LibraryCache(), index: index, delay: .milliseconds(10)
        )
        defer { withExtendedLifetime(indexer) {} }
        let started = await awaitEventually { recorder.all.count == 3 }
        XCTAssertTrue(started)
        let revision = favourites.collectionRevision
        let failed = TestFixtures.item(id: "failed", type: .musicAlbum)
        let song = TestFixtures.item(id: "song")
        favourites.toggle(failed)
        favourites.toggle(song)
        let settled = await awaitEventually { !favourites.isBusy(failed) && !favourites.isBusy(song) }
        XCTAssertTrue(settled)
        XCTAssertEqual(favourites.collectionRevision, revision)
        let album = TestFixtures.item(id: "album", type: .musicAlbum)
        favourites.toggle(album)
        await expectResults(["album"])
        favourites.toggle(album)
        await expectResults([])
    }

    func testDownloadRestrictionHidesFilesAndKeepsAnOldResultFromPlayingThem() async throws {
        let session = try restoredSession()
        let user = try XCTUnwrap(session.currentUser)
        URLProtocolStub.handler = { (try emptyResponse(for: $0, statusCode: 200), emptyItemsPayload) }
        saveSong()
        pins.pin(TestFixtures.item(id: "pin", type: .playlist), kind: .playlist)
        let indexer = SpotlightIndexer(
            session: session, downloads: downloads, pins: pins, favourites: FavouriteStore(),
            cache: LibraryCache(), index: index, delay: .milliseconds(10)
        )
        defer { withExtendedLifetime(indexer) {} }
        await expectResults(["song", "album", "artist", "pin"])
        let song = try XCTUnwrap(downloads.downloadedTrack(id: "song"))
        let result = try activity(song, user: user)
        session.updateCurrentUser(.init(id: user.id, policy: .init(
            authenticationProviderID: "auth", enableContentDownloading: false, passwordResetProviderID: "reset"
        )), from: try XCTUnwrap(session.client))
        await expectResults(["pin"])
        // The result now opens as an ordinary link: with downloading
        // restricted nothing on disk is offered, so the open falls through to
        // the server, which no longer has the item either.
        URLProtocolStub.handler = { request in
            if request.url?.path.hasPrefix("/jellyfin/Items/") == true {
                return (try emptyResponse(for: request, statusCode: 404), Data())
            }
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = LinkRouter(session: session, playbackRouter: PlaybackRouter(player: player), downloads: downloads)
        XCTAssertTrue(router.handleSpotlight(result))
        _ = await awaitEventually { router.errorMessage != nil }
        XCTAssertTrue(player.queue.isEmpty, "A restricted account's saved file must not play")
        XCTAssertEqual(router.errorMessage, LinkRouter.itemUnavailableMessage)
    }

    private func activity(_ item: BaseItemDto, user: SessionStore.StoredUser) throws -> NSUserActivity {
        let record = try XCTUnwrap(SpotlightItem(item, account: SpotlightItem.ID.account(for: user)))
        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: record.searchableItem().uniqueIdentifier]
        return activity
    }

    func testOpeningResultsChecksAccountAndUsesLocalTracksAndGroupDestinations() async throws {
        let session = try restoredSession()
        let user = try XCTUnwrap(session.currentUser)
        let player = PlayerController(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        player.configure(client: TestFixtures.offlineClient())
        defer { player.clearQueue() }
        let router = LinkRouter(session: session, playbackRouter: PlaybackRouter(player: player), downloads: downloads)
        saveSong()
        let song = try XCTUnwrap(downloads.downloadedTrack(id: "song"))
        var other = user
        other.id = "other-user"
        XCTAssertFalse(router.handleSpotlight(try activity(song, user: other)))
        other = user
        other.serverId = "other-server"
        XCTAssertFalse(router.handleSpotlight(try activity(song, user: other)))
        XCTAssertFalse(router.handleSpotlight(NSUserActivity(activityType: CSSearchableItemActionType)))
        XCTAssertTrue(player.queue.isEmpty)

        // A song result opens as its start-playback link, which plays the
        // saved track with no server involved.
        URLProtocolStub.handler = { request in
            XCTFail("A downloaded song plays from disk: \(request.url?.path ?? "")")
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }
        XCTAssertTrue(router.handleSpotlight(try activity(song, user: user)))
        _ = await awaitEventually { player.currentItem != nil }
        XCTAssertEqual(player.currentItem?.id, "song")

        // A downloaded album opens its offline detail the same way.
        let album = try XCTUnwrap(downloads.downloadedAlbums().first)
        XCTAssertTrue(router.handleSpotlight(try activity(album.item, user: user)))
        _ = await awaitEventually { router.pendingNavigation != nil }
        XCTAssertEqual(router.pendingNavigation?.section, .downloads)
        XCTAssertEqual(router.pendingNavigation?.download, DownloadedGroupRef(album))
        router.reset()
        XCTAssertNil(router.pendingNavigation)
    }

    func testOpeningServerOnlyResultResolvesItThroughTheLibraryRouter() async throws {
        let session = try restoredSession()
        URLProtocolStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/jellyfin/Items/playlist")
            return (try emptyResponse(for: request, statusCode: 200), singleItemPayload(id: "playlist", type: "Playlist"))
        }
        let router = LinkRouter(session: session, playbackRouter: PlaybackRouter(player: PlayerController()), downloads: downloads)
        let playlist = TestFixtures.item(id: "playlist", type: .playlist)
        let result = try activity(playlist, user: XCTUnwrap(session.currentUser))
        XCTAssertTrue(router.handleSpotlight(result))
        _ = await awaitEventually { router.pendingNavigation != nil }
        XCTAssertEqual(router.pendingNavigation?.section, .playlists)
        XCTAssertEqual(router.pendingNavigation?.item.id, "playlist")
        XCTAssertNil(router.pendingNavigation?.download)
    }

    /// The URL scheme is the basis of the index: a link to a downloaded
    /// collection opens its offline detail without touching the server.
    func testLinkToDownloadedGroupOpensTheOfflineDetail() async throws {
        let session = try restoredSession()
        URLProtocolStub.handler = { request in
            XCTFail("A downloaded group opens from disk: \(request.url?.path ?? "")")
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }
        saveSong()
        let router = LinkRouter(
            session: session, playbackRouter: PlaybackRouter(player: PlayerController()), downloads: downloads
        )
        router.handle(URL(string: "jellyjams://server-id/album")!)
        _ = await awaitEventually { router.pendingNavigation != nil }
        XCTAssertEqual(router.pendingNavigation?.section, .downloads)
        XCTAssertEqual(router.pendingNavigation?.download?.id, "album")
        XCTAssertNil(router.errorMessage)
    }

    /// A start-playback link to a downloaded song plays the saved file, so a
    /// Spotlight song result works with no server at all.
    func testStartPlaybackLinkToDownloadedSongPlaysTheSavedTrack() async throws {
        let session = try restoredSession()
        URLProtocolStub.handler = { request in
            XCTFail("A downloaded song plays from disk: \(request.url?.path ?? "")")
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }
        saveSong()
        let player = PlayerController(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        player.configure(client: TestFixtures.offlineClient())
        defer { player.clearQueue() }
        let router = LinkRouter(session: session, playbackRouter: PlaybackRouter(player: player), downloads: downloads)
        router.handle(URL(string: "jellyjams://server-id/song?startplayback=true")!)
        _ = await awaitEventually { player.currentItem != nil }
        XCTAssertEqual(player.currentItem?.id, "song")
        XCTAssertNil(router.errorMessage)
    }
}
#endif
