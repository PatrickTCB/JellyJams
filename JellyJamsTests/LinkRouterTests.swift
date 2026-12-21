import XCTest
@testable import JellyJams

/// Link opening end to end: a signed-in session against a stubbed server,
/// the real ``LinkRouter`` and the real ``PlayerController`` (on an offline
/// client, so queue bookkeeping runs without audio, as in the player suites).
@MainActor
final class LinkRouterTests: XCTestCase {
    private let currentUserKey = "jellyjams.currentUser"
    private var savedUser: Data?

    override func setUp() async throws {
        // Sign-in persists over the host app's own session; leave it as found.
        savedUser = UserDefaults.standard.data(forKey: currentUserKey)
    }

    override func tearDown() async throws {
        URLProtocolStub.handler = nil
        if let savedUser {
            UserDefaults.standard.set(savedUser, forKey: currentUserKey)
        } else {
            UserDefaults.standard.removeObject(forKey: currentUserKey)
        }
        try? Keychain.delete(account: "link-user")
    }

    // MARK: - Navigation

    func testAlbumLinkNavigatesToTheAlbumsSection() async throws {
        let (router, player) = try await signedInRouter(items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))])

        router.handle(link("album-1"))
        await awaitOutcome(router, player: player)

        let pending = try XCTUnwrap(router.pendingNavigation)
        XCTAssertEqual(pending.section, .albums)
        XCTAssertEqual(pending.item.id, "album-1")
        XCTAssertEqual(pending.item.itemType, .musicAlbum)
        XCTAssertNil(router.errorMessage)
        XCTAssertTrue(player.queue.isEmpty, "Opening is not playing")
    }

    func testArtistLinkNavigatesToTheArtistsSection() async throws {
        let (router, player) = try await signedInRouter(items: ["artist-1": (200, singleItemPayload(id: "artist-1", type: "MusicArtist"))])

        router.handle(link("artist-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.pendingNavigation?.section, .artists)
        XCTAssertEqual(router.pendingNavigation?.item.id, "artist-1")
    }

    func testPlaylistLinkNavigatesToThePlaylistsSection() async throws {
        let (router, player) = try await signedInRouter(items: ["playlist-1": (200, singleItemPayload(id: "playlist-1", type: "Playlist"))])

        router.handle(link("playlist-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.pendingNavigation?.section, .playlists)
        XCTAssertEqual(router.pendingNavigation?.item.id, "playlist-1")
    }

    /// A song has no page of its own: the link opens the album it belongs to,
    /// as the stub the album page loads by.
    func testSongLinkNavigatesToItsAlbum() async throws {
        let song = Data(#"{"Id":"song-1","Name":"Song One","Type":"Audio","AlbumId":"album-1","Album":"Album One"}"#.utf8)
        let (router, player) = try await signedInRouter(items: ["song-1": (200, song)])

        router.handle(link("song-1"))
        await awaitOutcome(router, player: player)

        let pending = try XCTUnwrap(router.pendingNavigation)
        XCTAssertEqual(pending.section, .albums)
        XCTAssertEqual(pending.item.id, "album-1")
        XCTAssertEqual(pending.item.itemType, .musicAlbum)
    }

    func testCompletingTheNavigationClearsIt() async throws {
        let (router, player) = try await signedInRouter(items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))])

        router.handle(link("album-1"))
        await awaitOutcome(router, player: player)
        XCTAssertNotNil(router.pendingNavigation)

        router.completePendingNavigation()

        XCTAssertNil(router.pendingNavigation)
    }

    /// The shell's tab switch and the stack's push are staged together but
    /// consumed independently, so one half clearing its signal can never take
    /// the other half's — the race that used to lose the push or the switch.
    func testTabSwitchAndPushAreStagedAndConsumedIndependently() async throws {
        let (router, player) = try await signedInRouter(items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))])

        router.handle(link("album-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.pendingNavigation?.item.id, "album-1")
        XCTAssertEqual(router.navigationRequest?.item.id, "album-1")

        router.completePendingNavigation()
        XCTAssertNil(router.pendingNavigation)
        XCTAssertEqual(router.navigationRequest?.item.id, "album-1",
                       "The push must not clear the shell's switch signal")

        router.completeNavigationRequest()
        XCTAssertNil(router.navigationRequest)
    }

    /// The player's artwork and artist credit stage through ``navigate(to:)``
    /// directly — the item is already in hand, so no server round trip and no
    /// link to resolve. A song opens its album, as a song link does.
    func testInAppNavigationOpensASongsAlbum() async throws {
        let (router, _) = try await signedInRouter(items: [:])
        let song = BaseItemDto(album: "Album One", albumID: "album-1", id: "song-1", name: "Song One", type: .audio)

        router.navigate(to: song)

        let pending = try XCTUnwrap(router.pendingNavigation)
        XCTAssertEqual(pending.section, .albums)
        XCTAssertEqual(pending.item.id, "album-1")
        XCTAssertEqual(pending.item.itemType, .musicAlbum)
        XCTAssertNil(router.errorMessage)
    }

    func testInAppNavigationOpensAnArtist() async throws {
        let (router, _) = try await signedInRouter(items: [:])
        let song = BaseItemDto(
            artistItems: [NameIDPair(id: "artist-1", name: "Artist One")],
            id: "song-1",
            name: "Song One",
            type: .audio
        )

        router.navigate(to: try XCTUnwrap(song.artistNavigationItem))

        XCTAssertEqual(router.pendingNavigation?.section, .artists)
        XCTAssertEqual(router.pendingNavigation?.item.id, "artist-1")
        XCTAssertNil(router.errorMessage)
    }

    // MARK: - Playback

    func testStartPlaybackPlaysTheAlbumFromItsFirstTrack() async throws {
        let (router, player) = try await signedInRouter(
            items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))],
            tracks: itemsPayload([("t1", "Audio"), ("t2", "Audio")])
        )

        router.handle(link("album-1", query: "?startplayback=true"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["t1", "t2"])
        XCTAssertEqual(player.currentItem?.id, "t1")
        XCTAssertEqual(player.playbackSource?.id, "album-1")
        XCTAssertFalse(player.isShuffled)
        XCTAssertNil(router.pendingNavigation, "Playing needs no navigation")
        XCTAssertNil(router.errorMessage)
    }

    func testStartPlaybackPlaysASongAlone() async throws {
        let song = Data(#"{"Id":"song-1","Name":"Song One","Type":"Audio","AlbumId":"album-1","Album":"Album One"}"#.utf8)
        let (router, player) = try await signedInRouter(items: ["song-1": (200, song)])

        router.handle(link("song-1", query: "?startplayback=true"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["song-1"])
        XCTAssertNil(router.pendingNavigation)
        XCTAssertNil(router.errorMessage)
    }

    func testStartPlaybackPlaysAPlaylist() async throws {
        let (router, player) = try await signedInRouter(
            items: ["playlist-1": (200, singleItemPayload(id: "playlist-1", type: "Playlist"))],
            tracks: itemsPayload([("t1", "Audio"), ("t2", "Audio")])
        )

        router.handle(link("playlist-1", query: "?startplayback=true"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["t1", "t2"])
        XCTAssertEqual(player.playbackSource?.id, "playlist-1")
        XCTAssertNil(router.errorMessage)
    }

    /// "Play an artist" shuffles their catalogue — the same semantics Siri's
    /// play requests carry.
    func testStartPlaybackShufflesAnArtist() async throws {
        let (router, player) = try await signedInRouter(
            items: ["artist-1": (200, singleItemPayload(id: "artist-1", type: "MusicArtist"))],
            tracks: itemsPayload([("t1", "Audio"), ("t2", "Audio")])
        )

        router.handle(link("artist-1", query: "?startplayback=true"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(player.queue.count, 2)
        XCTAssertTrue(player.isShuffled)
        XCTAssertEqual(player.playbackSource?.id, "artist-1")
    }

    func testStartPlaybackFalseNavigatesInstead() async throws {
        let (router, player) = try await signedInRouter(items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))])

        router.handle(link("album-1", query: "?startplayback=false"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.pendingNavigation?.item.id, "album-1")
        XCTAssertTrue(player.queue.isEmpty)
    }

    func testEmptyCollectionPlaybackReportsItsMessage() async throws {
        let (router, player) = try await signedInRouter(
            items: ["album-1": (200, singleItemPayload(id: "album-1", type: "MusicAlbum"))],
            tracks: emptyItemsPayload
        )

        router.handle(link("album-1", query: "?startplayback=true"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, JellyfinError.emptyCollection("album-1").errorDescription)
        XCTAssertTrue(player.queue.isEmpty)
    }

    // MARK: - Refusals

    /// A playlist another user owns answers like a missing item; the message
    /// covers both without telling them apart.
    func testMissingItemReportsUnavailable() async throws {
        let (router, player) = try await signedInRouter(items: ["gone": (404, Data())])

        router.handle(link("gone"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, LinkRouter.itemUnavailableMessage)
        XCTAssertNil(router.pendingNavigation)
    }

    func testForbiddenItemReportsUnavailable() async throws {
        let (router, player) = try await signedInRouter(items: ["private": (403, Data())])

        router.handle(link("private"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, LinkRouter.itemUnavailableMessage)
        XCTAssertNil(router.pendingNavigation)
    }

    func testWrongServerReportsWithoutALookup() async throws {
        let (router, player) = try await signedInRouter(items: [:])
        // Item ids are server-local: the wrong server must not even be asked.
        URLProtocolStub.handler = { request in
            XCTFail("A link for another server must not reach the signed-in one: \(request.url?.path ?? "")")
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }

        router.handle(link("album-1", server: "other-server"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, "This link is for a different server than the one you're signed in to.")
        XCTAssertNil(router.pendingNavigation)
    }

    func testSignedOutLinkReportsSignIn() async throws {
        URLProtocolStub.handler = { request in
            XCTFail("A signed-out link must not reach the network: \(request.url?.path ?? "")")
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }
        let player = PlayerController()
        let router = LinkRouter(session: SessionStore(), playbackRouter: PlaybackRouter(player: player))

        router.handle(link("album-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, "You need to be signed in to open this link.")
        XCTAssertNil(router.pendingNavigation)
    }

    func testUnsupportedItemKindReports() async throws {
        let (router, player) = try await signedInRouter(items: ["video-1": (200, singleItemPayload(id: "video-1", type: "Video"))])

        router.handle(link("video-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, "Jelly Jams can’t open this kind of library item.")
        XCTAssertNil(router.pendingNavigation)
    }

    func testSongWithoutAnAlbumReports() async throws {
        let (router, player) = try await signedInRouter(items: ["song-1": (200, singleItemPayload(id: "song-1", type: "Audio"))])

        router.handle(link("song-1"))
        await awaitOutcome(router, player: player)

        XCTAssertEqual(router.errorMessage, "This song has no album to open.")
        XCTAssertNil(router.pendingNavigation)
    }

    // MARK: - Fixtures

    private func link(_ itemId: String, server: String = "server-id", query: String = "") -> URL {
        URL(string: "jellyjams://\(server)/\(itemId)\(query)")!
    }

    /// A session signed in to `server-id` and the router over it, with the
    /// player on an offline client so queue state advances without audio.
    private func signedInRouter(
        items: [String: (status: Int, payload: Data)],
        tracks: Data = emptyItemsPayload
    ) async throws -> (LinkRouter, PlayerController) {
        installServer(items: items, tracks: tracks)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let session = SessionStore(sessionConfiguration: configuration)
        try await session.signIn(serverURLString: "https://example.com/jellyfin", username: "link-user", password: "hunter2")

        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        return (LinkRouter(session: session, playbackRouter: PlaybackRouter(player: player)), player)
    }

    /// Routes the sign-in conversation and the reads a link triggers: the
    /// item lookup (`GET /Items/{id}`) answers from `items`, and collection
    /// expansion (`GET /Items`, `GET /Playlists/{id}/Items`) from `tracks`.
    private func installServer(items: [String: (status: Int, payload: Data)], tracks: Data) {
        URLProtocolStub.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/jellyfin/System/Info/Public":
                return (
                    try emptyResponse(for: request, statusCode: 200),
                    Data(#"{"Id":"server-id","ServerName":"Test Server"}"#.utf8)
                )
            case "/jellyfin/Users/AuthenticateByName":
                return (
                    try emptyResponse(for: request, statusCode: 200),
                    Data(#"{"AccessToken":"link-token","User":{"Id":"link-user","Name":"Link User"}}"#.utf8)
                )
            case "/jellyfin/Sessions/Logout":
                return (try emptyResponse(for: request, statusCode: 204), Data())
            case "/jellyfin/Items":
                return (try emptyResponse(for: request, statusCode: 200), tracks)
            default:
                if path.hasPrefix("/jellyfin/Items/") {
                    let id = String(path.dropFirst("/jellyfin/Items/".count))
                    if let answer = items[id] {
                        return (try emptyResponse(for: request, statusCode: answer.status), answer.payload)
                    }
                }
                if path.hasPrefix("/jellyfin/Playlists/") {
                    return (try emptyResponse(for: request, statusCode: 200), tracks)
                }
                XCTFail("Unexpected request: \(path)")
                return (try emptyResponse(for: request, statusCode: 500), Data())
            }
        }
    }

    /// Waits for whichever outcome the link lands on: a staged navigation,
    /// a reported error, or a queue that started playing.
    private func awaitOutcome(_ router: LinkRouter, player: PlayerController) async {
        _ = await awaitEventually {
            router.pendingNavigation != nil || router.errorMessage != nil || !player.queue.isEmpty
        }
    }
}
