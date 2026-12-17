import Foundation
import JellyfinAPI
import Synchronization
import XCTest
@testable import JellyJams

/// The same event stream as the SDK session, including decoding Jellyfin's
/// wire envelopes. The sign-in and subsequent HTTP reads use the normal SDK.
private final class TestEventSource: JellyfinEventSource {
    typealias Stream = AsyncThrowingStream<JellyfinSocket.Session.Event, Error>
    let events: Stream
    let sender: Stream.Continuation
    private let closed = Mutex(false)

    init() {
        (events, sender) = Stream.makeStream()
    }

    var disconnected: Bool { closed.withLock { $0 } }

    func connected() {
        sender.yield(.connected(URL(string: "wss://example.com/jellyfin/socket")!))
    }

    func disconnect() {
        closed.withLock { $0 = true }
        sender.finish()
    }

    func send(_ json: String) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        sender.yield(.message(try decoder.decode(OutboundWebSocketMessage.self, from: Data(json.utf8))))
    }
}

@MainActor
final class JellyfinUpdatesTests: XCTestCase {
    private let userKey = "jellyjams.currentUser"
    private var previousUser: Data?
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var sources: [TestEventSource] = []
    private var source: TestEventSource { sources[0] }
    private let requests = RequestRecorder()
    private var session: SessionStore!
    private var cache: LibraryCache!
    private var favourites: FavouriteStore!
    private var playlists: PlaylistStore!
    private var downloads: DownloadStore!
    private var playerDownloads: DownloadStore!
    private var player: PlayerController!
    private var handover: HandoverService!
    private var updates: JellyfinUpdates!

    override func setUp() async throws {
        previousUser = UserDefaults.standard.data(forKey: userKey)
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            let json: String
            switch request.url?.path {
            case "/jellyfin/System/Info/Public":
                json = #"{"Id":"server","ServerName":"Home"}"#
            case "/jellyfin/Users/AuthenticateByName":
                json = #"{"User":{"Id":"socket-user","Name":"Listener"},"AccessToken":"test-token"}"#
            case "/jellyfin/Users/Me":
                json = #"{"Id":"socket-user","Name":"Refreshed","Policy":{"AuthenticationProviderId":"auth","PasswordResetProviderId":"reset","EnableContentDownloading":false}}"#
            case "/jellyfin/UserViews":
                json = #"{"Items":[{"Id":"music","Name":"Records","CollectionType":"music"},{"Id":"movies","Name":"Film","CollectionType":"movies"}]}"#
            case "/jellyfin/Items":
                json = #"{"Items":[{"Id":"playlist","Name":"Mix","Type":"Playlist"}]}"#
            case "/jellyfin/UserFavoriteItems/song":
                json = #"{"Key":"song"}"#
            case "/jellyfin/System/Ping":
                json = "Jellyfin Server"
            default:
                json = "{}"
            }
            return (try emptyResponse(for: request, statusCode: 200), Data(json.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolStub.self]
        session = SessionStore(sessionConfiguration: config, serverRecoveryDelay: .milliseconds(250))
        try await session.signIn(serverURLString: "https://example.com/jellyfin", username: "Listener", password: "pw")
        cache = LibraryCache()
        favourites = FavouriteStore()
        favourites.configure(client: session.client)
        playlists = PlaylistStore()
        playlists.configure(client: session.client)
        downloads = DownloadStore(directory: directory, session: URLSession(configuration: config))
        downloads.configure(client: session.client)
        // The transport commands land on a real player through the handover
        // applier, exactly as the app wires them. Its tracks are backed by
        // playable files: an offline stream URL would fail asynchronously
        // and pause the player mid-assertion. Only the download paths serve
        // the WAV — the stores' own loads keep their recorded answers.
        let wav = Self.silentWAV(seconds: 60)
        let recordedHandler = URLProtocolStub.handler
        URLProtocolStub.handler = { request in
            guard request.url?.path.hasSuffix("/Download") == true else {
                return try recordedHandler!(request)
            }
            return (try emptyResponse(for: request, statusCode: 200), wav)
        }
        playerDownloads = DownloadStore(
            directory: directory.appending(path: "player"),
            session: URLSession(configuration: config)
        )
        playerDownloads.configure(client: TestFixtures.stubbedClient(policy: UserMediaPolicy()))
        playerDownloads.download(BaseItemDto(container: "wav", id: "a", name: "a", type: .audio))
        playerDownloads.download(BaseItemDto(container: "wav", id: "b", name: "b", type: .audio))
        let downloaded = await awaitEventually(timeout: 10) {
            self.playerDownloads.isDownloaded(TestFixtures.item(id: "a"))
                && self.playerDownloads.isDownloaded(TestFixtures.item(id: "b"))
        }
        URLProtocolStub.handler = recordedHandler
        XCTAssertTrue(downloaded, "The playable files must land before the tests")
        player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient(policy: UserMediaPolicy()))
        player.configure(downloads: playerDownloads)
        handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        startUpdates(retryInterval: .milliseconds(150))
        await expect { self.playlists.hasPlaylists }
    }

    private func startUpdates(retryInterval: Duration) {
        updates?.configure(client: nil)
        sources = []
        updates = JellyfinUpdates(
            session: session, cache: cache, favourites: favourites,
            playlists: playlists, downloads: downloads, handover: handover,
            retryInterval: retryInterval
        ) { [unowned self] _ in
            let source = TestEventSource()
            sources.append(source)
            return source
        }
        updates.configure(client: session.client)
    }

    override func tearDown() async throws {
        updates?.configure(client: nil)
        updates = nil
        player?.clearQueue()
        player?.forgetEverything()
        player = nil
        handover = nil
        playerDownloads = nil
        session = nil
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        UserDefaults.standard.set(previousUser, forKey: userKey)
        try? Keychain.delete(account: "socket-user")
        try? FileManager.default.removeItem(at: directory)
    }

    private func expect(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let met = await awaitEventually { condition() }
        XCTAssertTrue(met, file: file, line: line)
    }

    /// A playable minute of silence, the same fixture the handover audio
    /// tests use: real WAV bytes an AVPlayerItem accepts without a network.
    private static func silentWAV(seconds: Int) -> Data {
        let sampleRate = 8000
        let dataSize = sampleRate * seconds * 2
        var data = Data()
        func append(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func appendLE32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendLE16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF"); appendLE32(UInt32(36 + dataSize)); append("WAVE")
        append("fmt "); appendLE32(16); appendLE16(1); appendLE16(1)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 2)); appendLE16(2); appendLE16(16)
        append("data"); appendLE32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        return data
    }

    private func load(_ list: LibraryList, items: [BaseItemDto]) async -> PagedItems {
        let model = cache.items(for: list)
        await model.load(model.query) { _, _ in BaseItemDtoQueryResult(items: items) }
        return model
    }

    func testUserDataUpdatesHeartsHistoryAndOfflineSnapshotsWithoutWritingToJellyfin() async throws {
        let song = TestFixtures.item(id: "song", isFavourite: true)
        let songs = await load(.songs, items: [song])
        let liked = await load(.favouriteSongs, items: [song])
        downloads.entries["song"] = .init(track: song, filename: "song.mp3", order: 1, sources: ["song"])
        let initialCount = requests.all.count
        try source.send(#"{"MessageType":"UserDataChanged","Data":{"UserId":"other","UserDataList":[{"Key":"other-item","IsFavorite":true}]}}"#)
        try source.send(#"""
        {"MessageType":"UserDataChanged","Data":{"UserId":"socket-user","UserDataList":[
          {"Key":"different-key","ItemId":"song","IsFavorite":false,"PlayCount":7,"Played":true,"LastPlayedDate":"2026-08-19T16:00:00Z"},
          {"Key":"album","IsFavorite":true}
        ]}}
        """#)
        await expect { self.cache.historyRevision == 1 }
        XCTAssertFalse(favourites.isFavourite(song))
        XCTAssertTrue(favourites.isFavourite(TestFixtures.item(id: "album")))
        XCTAssertFalse(favourites.isFavourite(TestFixtures.item(id: "other-item")))
        XCTAssertEqual(songs.items.first?.userData?.playCount, 7)
        XCTAssertNotNil(songs.items.first?.userData?.lastPlayedDate)
        XCTAssertTrue(songs.hasLoadedOnce)
        XCTAssertFalse(liked.hasLoadedOnce, "Favourite membership needs a fresh query")
        XCTAssertEqual(downloads.downloadedTrack(id: "song")?.userData?.playCount, 7)
        XCTAssertEqual(requests.all.count, initialCount)
    }

    func testLibraryEditsInvalidateRelatedPagesAndCoalesceStructuralChanges() async throws {
        let song = TestFixtures.item(id: "song")
        let songs = await load(.songs, items: [song])
        let albums = await load(.albums, items: [TestFixtures.item(id: "album", type: .musicAlbum)])
        albums.sortBy = .productionYear
        let oldKey = songs.loadKey()
        try source.send(#"{"MessageType":"LibraryChanged","Data":{"ItemsUpdated":["song"]}}"#)
        await expect { self.cache.revision == 1 }
        XCTAssertNotEqual(songs.loadKey(), oldKey)
        XCTAssertFalse(songs.hasLoadedOnce)
        XCTAssertTrue(albums.hasLoadedOnce)
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Items"), 1)

        try source.send(#"{"MessageType":"LibraryChanged","Data":{"ItemsAdded":["new"]}}"#)
        try source.send(#"{"MessageType":"LibraryChanged","Data":{"FoldersRemovedFrom":["folder"],"ItemsRemoved":["album"]}}"#)
        await expect { self.requests.count(forPath: "/jellyfin/Items") == 2 }
        XCTAssertEqual(cache.revision, 2)
        XCTAssertFalse(albums.hasLoadedOnce)
        XCTAssertEqual(albums.sortBy, .productionYear)
        XCTAssertTrue(albums === cache.items(for: .albums))
    }

    func testInvalidationRetiresInFlightResultsAndAnArtistsDependentSongs() async throws {
        let artist = TestFixtures.item(id: "artist", type: .musicArtist)
        let artists = await load(.artists, items: [artist])
        let songs = await load(.songs, items: [BaseItemDto(artistItems: [.init(id: "artist")], id: "song", type: .audio)])
        let pending = cache.items(for: .favouriteArtists)
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            await pending.load(pending.query) { _, _ in
                for await _ in gate.stream {}
                return BaseItemDtoQueryResult(items: [artist])
            }
        }
        await expect { pending.isLoading }
        try source.send(#"{"MessageType":"LibraryChanged","Data":{"ItemsUpdated":["artist"]}}"#)
        await expect { self.cache.revision == 1 }
        gate.continuation.finish()
        await task.value
        XCTAssertTrue(artists.items.isEmpty)
        XCTAssertTrue(songs.items.isEmpty)
        XCTAssertTrue(pending.items.isEmpty, "The response predating the edit cannot repopulate the list")
    }

    func testUpdatedAccountChangesLiveAndRestoredPermissionsWithoutReplacingTheSocket() async throws {
        let client = try XCTUnwrap(session.client)
        try source.send(#"{"MessageType":"UserDeleted","Data":"someone-else"}"#)
        try source.send(#"""
        {"MessageType":"UserUpdated","Data":{"Id":"socket-user","Name":"New Name",
          "Policy":{"AuthenticationProviderId":"auth","PasswordResetProviderId":"reset",
                    "EnableMediaPlayback":false,"EnableContentDownloading":false,"EnableLyricManagement":true}}}
        """#)
        await expect { self.session.isBrowseOnly }
        XCTAssertEqual(session.currentUser?.name, "New Name")
        XCTAssertFalse(session.canDownload)
        XCTAssertTrue(client === session.client)
        XCTAssertThrowsError(try client.streamURL(itemId: "song", mediaSourceId: nil))
        XCTAssertThrowsError(try client.downloadURL(itemId: "song"))
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Users/Me"), 0)
        updates.configure(client: client)
        XCTAssertFalse(source.disconnected)
        let restored = SessionStore()
        restored.restore()
        XCTAssertTrue(restored.isBrowseOnly)
        XCTAssertEqual(restored.currentUser?.policy?.enableLyricManagement, true)
        XCTAssertEqual(restored.currentUser?.name, "New Name")

        try source.send(#"{"MessageType":"UserUpdated","Data":{"Id":"socket-user"}}"#)
        await expect { self.session.currentUser?.name == "Refreshed" }
        XCTAssertFalse(session.isBrowseOnly)
        XCTAssertFalse(session.canDownload)
    }

    func testRemovalClearsOnlyTheCurrentAccountAndStopsTheSocket() async throws {
        try source.send(#"{"MessageType":"UserUpdated","Data":{"Id":"other","Name":"Other"}}"#)
        try source.send(#"{"MessageType":"UserDeleted","Data":"socket-user"}"#)
        await expect { self.source.disconnected }
        XCTAssertFalse(session.isSignedIn)
        XCTAssertTrue(session.errorMessage?.contains("Listener") == true)
        XCTAssertNil(try Keychain.get(account: "socket-user"))
        XCTAssertNil(UserDefaults.standard.data(forKey: userKey))
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Sessions/Logout"), 0)
    }

    func testSignOutRetiresBufferedEventsAndAnyLateAccountResponse() async throws {
        let previous = try XCTUnwrap(session.client)
        URLProtocolStub.responseDelay = { $0.url?.path.hasSuffix("/Users/Me") == true ? 0.2 : 0 }
        try source.send(#"{"MessageType":"UserUpdated","Data":{"Id":"socket-user"}}"#)
        await expect { self.requests.count(forPath: "/jellyfin/Users/Me") == 1 }
        try source.send(#"{"MessageType":"ServerShuttingDown"}"#)
        session.signOut()
        updates.configure(client: nil)
        XCTAssertTrue(source.disconnected)
        try await session.signIn(serverURLString: "https://example.com/jellyfin", username: "Listener", password: "pw")
        session.userDeleted("socket-user", from: previous)
        XCTAssertTrue(session.isSignedIn)
        XCTAssertNil(session.serverInterruption)
        XCTAssertEqual(session.currentUser?.name, "Listener")
    }

    func testOnlyMusicScanProgressIsShownAndCompletionClearsIt() async throws {
        try source.send(#"{"MessageType":"RefreshProgress","Data":{"ItemId":"movies","Progress":"80"}}"#)
        try source.send(#"{"MessageType":"RefreshProgress","Data":{"ItemId":"music","Progress":"12.5"}}"#)
        await expect { !self.updates.musicRefreshes.isEmpty }
        XCTAssertEqual(updates.musicRefreshes, [.init(id: "music", name: "Records", percent: 12.5)])
        XCTAssertEqual(requests.count(forPath: "/jellyfin/UserViews"), 1)
        try source.send(#"{"MessageType":"RefreshProgress","Data":{"ItemId":"music","Progress":"100"}}"#)
        await expect { self.updates.musicRefreshes.isEmpty }
    }

    func testServerNoticesOutrankAnOlderPingAndRecoveryKeepsTheAccount() async throws {
        source.connected()
        URLProtocolStub.responseDelay = { _ in 0.15 }
        let ping = Task { await session.checkServerReachability() }
        await expect { self.requests.all.contains { $0.path.hasSuffix("/Ping") } }
        try source.send(#"{"MessageType":"ServerRestarting"}"#)
        await expect { self.session.serverInterruption == .restarting }
        await ping.value
        XCTAssertFalse(session.serverReachable)
        try source.send(#"{"MessageType":"ServerShuttingDown"}"#)
        source.sender.yield(.disconnected)
        await expect { self.session.serverInterruption == .shuttingDown }
        XCTAssertTrue(session.isSignedIn)
        XCTAssertFalse(session.serverReachable)

        source.connected()
        await expect { self.session.serverReachable }
        XCTAssertNil(session.serverInterruption)
        XCTAssertTrue(session.isSignedIn)
    }

    // MARK: - A socket that fails independently of the HTTP service

    func testSocketDropCannotSendTheListenerOffline() async throws {
        source.connected()
        try source.send(#"{"MessageType":"RefreshProgress","Data":{"ItemId":"music","Progress":"50"}}"#)
        await expect { !self.updates.musicRefreshes.isEmpty }
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            throw URLError(.timedOut)
        }
        source.sender.yield(.disconnected)
        await expect { self.updates.musicRefreshes.isEmpty }
        XCTAssertTrue(session.serverReachable, "A dropped socket must not switch tabs or interrupt the HTTP session")
        XCTAssertNil(session.serverInterruption)
        XCTAssertNil(session.errorMessage)
        XCTAssertTrue(session.isSignedIn)
        XCTAssertEqual(requests.count(forPath: "/jellyfin/System/Ping"), 0)
    }

    func testHTTPRecoversAfterRestartWhileWebSocketUpgradesKeepFailing() async throws {
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            let startingUp = requests.count(forPath: "/jellyfin/System/Ping") == 1
            return (try emptyResponse(for: request, statusCode: startingUp ? 503 : 200), Data("Jellyfin Server".utf8))
        }
        source.connected()
        try source.send(#"{"MessageType":"ServerRestarting"}"#)
        source.sender.yield(.disconnected)
        source.sender.yield(.connecting)
        await expect { self.session.serverInterruption == .restarting }
        await expect { self.session.serverReachable }
        XCTAssertEqual(requests.count(forPath: "/jellyfin/System/Ping"), 2)
        XCTAssertNil(session.serverInterruption)
    }

    func testTemporary403RetriesAfterCheckingTheHTTPAccount() async throws {
        source.sender.yield(.connecting)
        source.sender.finish(throwing: JellyfinSocket.Session.SocketError.unauthorized(statusCode: 403))
        let retried = await awaitEventually { self.sources.count == 2 }
        guard retried else { return XCTFail("The SDK ended the stream but HTTP still works") }
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Users/Me"), 1)
        XCTAssertEqual(requests.count(forPath: "/jellyfin/System/Ping"), 0)
        XCTAssertFalse(session.canDownload)
        XCTAssertTrue(session.isSignedIn)
        XCTAssertTrue(session.serverReachable)
        XCTAssertNil(session.errorMessage)

        sources[1].connected()
        try sources[1].send(#"{"MessageType":"UserDataChanged","Data":{"UserId":"socket-user","UserDataList":[{"Key":"song","IsFavorite":true}]}}"#)
        await expect { self.favourites.isFavourite(TestFixtures.item(id: "song")) }
    }

    func testFailedUpgradesCannotChangeReachabilityOrSignOut() async {
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            return (try emptyResponse(for: request, statusCode: 401), Data())
        }
        source.sender.finish(throwing: JellyfinSocket.Session.SocketError.reconnectAttemptsReached(URLError(.badServerResponse)))
        await expect { requests.count(forPath: "/jellyfin/Users/Me") >= 2 }
        XCTAssertEqual(sources.count, 1, "Wait for valid HTTP credentials before starting a fresh batch of upgrades")
        XCTAssertEqual(requests.count(forPath: "/jellyfin/System/Ping"), 0)
        XCTAssertTrue(session.isSignedIn)
        XCTAssertTrue(session.serverReachable)
        XCTAssertNil(session.errorMessage)
    }

    func testForegroundAndNetworkHintsOnlyRetryASuspendedSocketOnce() async {
        startUpdates(retryInterval: .seconds(900))
        updates.retryIfNeeded()
        XCTAssertFalse(source.disconnected)
        source.sender.finish(throwing: JellyfinSocket.Session.SocketError.unauthorized(statusCode: 401))
        await expect { self.source.disconnected }
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Users/Me"), 0)
        updates.retryIfNeeded()
        updates.retryIfNeeded()
        await expect { self.sources.count == 2 }
        XCTAssertEqual(requests.count(forPath: "/jellyfin/Users/Me"), 1)
        XCTAssertTrue(session.isSignedIn)
    }

    func testRepeatedImmediateDisconnectsAlsoExhaustTheRetryBudget() async {
        // Each first frame resets the SDK's failed-handshake count.
        for _ in 0 ..< 4 {
            source.sender.yield(.connecting)
            source.connected()
            source.sender.yield(.disconnected)
        }
        await expect { self.source.disconnected }
        XCTAssertTrue(session.serverReachable)
        XCTAssertNil(session.serverInterruption)
        XCTAssertEqual(requests.count(forPath: "/jellyfin/System/Ping"), 0)
    }

    func testRoutineReconnectPreservesConfirmedFavourites() async throws {
        source.connected()
        let queued = TestFixtures.item(id: "song")
        favourites.toggle(queued)
        await expect { !self.favourites.isBusy(queued) }
        XCTAssertTrue(favourites.isFavourite(queued))
        source.sender.yield(.disconnected)
        source.connected()
        await expect { self.session.currentUser?.name == "Refreshed" }
        XCTAssertTrue(favourites.isFavourite(queued), "A queued snapshot must not override a confirmed favourite")
        favourites.toggle(queued)
        await expect { !self.favourites.isBusy(queued) }
        XCTAssertEqual(requests.all.filter { $0.path.hasSuffix("/UserFavoriteItems/song") }.map(\.method), ["POST", "DELETE"])
    }

    func testRoutineReconnectPreservesPagesAndSearch() async throws {
        source.connected()
        let songs = cache.items(for: .songs)
        await songs.load(songs.query) { start, _ in
            BaseItemDtoQueryResult(items: [TestFixtures.item(id: "s\(start)")], startIndex: start, totalRecordCount: 3)
        }
        await songs.loadNextPage()
        let loaded = songs.loadKey()
        let search = cache.loadKey("search")
        source.sender.yield(.disconnected)
        source.sender.yield(.connecting)
        source.connected()
        await expect { songs.loadKey() != loaded }
        XCTAssertEqual(cache.loadKey("search"), search, "An ordinary reconnect is not a library edit")
        XCTAssertEqual(songs.items.compactMap(\.id), ["s0", "s1"])
        // The visible list gets a chance to revalidate. Even if that read
        // fails it can keep paging from where the listener left off.
        await songs.load(songs.query) { _, _ in throw URLError(.timedOut) }
        XCTAssertNil(songs.errorMessage)
        await songs.loadNextPage()
        XCTAssertEqual(songs.items.compactMap(\.id), ["s0", "s1", "s2"])
    }

    func testRevalidationKeepsRowsOnScreenUntilTheReplacementArrives() async throws {
        source.connected()
        let songs = await load(.songs, items: [TestFixtures.item(id: "a", name: "Old")])
        let oldKey = songs.loadKey()
        source.sender.yield(.disconnected)
        source.connected()
        await expect { songs.loadKey() != oldKey }

        await songs.load(songs.query) { _, _ in
            XCTAssertEqual(songs.items.first?.name, "Old")
            XCTAssertFalse(songs.isLoading, "A background check has no spinner")
            return BaseItemDtoQueryResult(items: [TestFixtures.item(id: "a", name: "New")], totalRecordCount: 1)
        }
        XCTAssertEqual(songs.items.first?.name, "New")
        XCTAssertFalse(songs.canLoadMore)
    }

    func testMissedFavouriteChangeReplacesOnlyAnAuthoritativeValue() async throws {
        source.connected()
        try source.send(#"{"MessageType":"UserDataChanged","Data":{"UserId":"socket-user","UserDataList":[{"Key":"song","IsFavorite":true},{"Key":"album","IsFavorite":true}]}}"#)
        let song = TestFixtures.item(id: "song")
        let album = TestFixtures.item(id: "album")
        await expect { self.favourites.isFavourite(song) && self.favourites.isFavourite(album) }
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            let json = #"{"Items":[{"Id":"song","UserData":{"Key":"song","IsFavorite":false}},{"Id":"album"}]}"#
            return (try emptyResponse(for: request, statusCode: 200), Data(json.utf8))
        }
        source.sender.yield(.disconnected)
        source.connected()
        await expect { !self.favourites.isFavourite(song) }
        XCTAssertTrue(favourites.isFavourite(album), "Missing user data is not an unfavourite")
        XCTAssertNil(favourites.errorMessage)
        let check = requests.all.last { $0.path.hasSuffix("/Items") }
        XCTAssertEqual(Set(check?.values(for: "ids") ?? []), ["song", "album"])
    }

    func testAConnectedSocketCannotEndAShutdownWhileHTTPIsDown() async throws {
        source.connected()
        try source.send(#"{"MessageType":"ServerShuttingDown"}"#)
        await expect { self.session.serverInterruption == .shuttingDown }
        let requests = requests
        URLProtocolStub.handler = { request in
            requests.record(request)
            return (try emptyResponse(for: request, statusCode: 503), Data())
        }
        source.sender.yield(.disconnected)
        source.connected()
        await expect { requests.count(forPath: "/jellyfin/System/Ping") >= 1 }
        XCTAssertFalse(session.serverReachable)
        XCTAssertEqual(session.serverInterruption, .shuttingDown)
    }

    func testInitialHandshakeFailuresReconcileAccountAndLibraryOnFirstSuccess() async {
        // Handshakes with no first frame emit .connecting again, with no
        // intervening .disconnected or error.
        let songs = await load(.songs, items: [TestFixtures.item(id: "song")])
        let loaded = songs.loadKey()
        source.sender.yield(.connecting)
        source.sender.yield(.connecting)
        source.connected()
        await expect { self.session.currentUser?.name == "Refreshed" && songs.loadKey() != loaded }
        XCTAssertEqual(songs.items.first?.id, "song")
        XCTAssertFalse(session.canDownload)
    }

    // MARK: - Remote transport

    func testPlaystateCommandsDriveThePlayerLikeHandoverOnes() async throws {
        source.connected()
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        XCTAssertTrue(player.isPlaying)

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Pause"}}"#)
        await expect { !self.player.isPlaying }

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Unpause"}}"#)
        await expect { self.player.isPlaying }

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"PlayPause"}}"#)
        await expect { !self.player.isPlaying }

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"NextTrack"}}"#)
        await expect { self.player.currentIndex == 1 }

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"PreviousTrack"}}"#)
        await expect { self.player.currentIndex == 0 }
    }

    func testUnsupportedCommandsAndPlayMessagesLeavePlaybackAlone() async throws {
        source.connected()
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Stop"}}"#)
        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Seek","SeekPositionTicks":100000000}}"#)
        try source.send(#"{"MessageType":"Play","Data":{"PlayCommand":"PlayNow","ItemIds":["a","b"]}}"#)
        // A supported command behind them proves the ignored ones were
        // delivered and processed first.
        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Pause"}}"#)
        await expect { !self.player.isPlaying }

        XCTAssertEqual(player.queue.count, 2)
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertLessThan(player.clock.currentTime, 5, "Seek must not move the position")
    }

    func testTransportCommandsAreDroppedAfterSignOut() async throws {
        source.connected()
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        XCTAssertTrue(player.isPlaying)

        session.signOut()
        updates.configure(client: nil)
        XCTAssertTrue(source.disconnected)

        try source.send(#"{"MessageType":"Playstate","Data":{"Command":"Pause"}}"#)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(player.isPlaying, "A retired socket must not command the player")
    }
}
