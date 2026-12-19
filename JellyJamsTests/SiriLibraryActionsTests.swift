#if os(iOS)
import AppIntents
import Foundation
import XCTest
@testable import JellyJams

/// The library writes behind Siri's action intents — "Add this song to my
/// workout playlist", "Love this song", "Ban this song" — exercised through
/// the same stores and stubbed wire the UI's own tests use.
@MainActor
final class SiriLibraryActionsTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        super.tearDown()
    }

    // MARK: - Add to playlist

    func testAddingASongWritesItToThePlaylistAndConfirms() async throws {
        let recorder = RequestRecorder()
        stubPlaylistWire(recorder)
        let client = TestFixtures.stubbedClient()
        let store = PlaylistStore()
        store.configure(client: client)
        await awaitEventually { !store.isLoading }

        let confirmation = try await SiriLibraryActions.add(
            .song(songEntity()), to: playlistEntity(), client: client, playlists: store
        )

        XCTAssertEqual(confirmation, "Added “Whiplash” to “Workout”.")
        let adds = recorder.all.filter { $0.path == "/jellyfin/Playlists/workout/Items" && $0.method == "POST" }
        XCTAssertEqual(adds.count, 1)
        XCTAssertEqual(adds.first?.values(for: "ids"), ["song-1"])
    }

    /// An album names its tracks, not itself: the add expands the collection
    /// the way the playlist sheet does, and the dialog says how many.
    func testAddingAnAlbumExpandsItsTracks() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            let recorded = RecordedRequest(request)
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            switch recorded.path {
            case "/jellyfin/Items":
                if recorded.value(for: "parentId") == "album-1" {
                    return (response, itemsPayload([(id: "t1", type: "Audio"), (id: "t2", type: "Audio")]))
                }
                return (response, playlistsPayload(ids: ["workout"]))
            case "/jellyfin/Playlists/workout/Users/user-id":
                return (response, Self.editablePermission)
            default:
                return (response, Data())
            }
        }
        let client = TestFixtures.stubbedClient()
        let store = PlaylistStore()
        store.configure(client: client)
        await awaitEventually { !store.isLoading }
        let album = AlbumEntity(
            item: TestFixtures.item(id: "album-1", name: "For All Kings", type: .musicAlbum),
            artworkURL: nil
        )

        let confirmation = try await SiriLibraryActions.add(
            .album(album), to: playlistEntity(), client: client, playlists: store
        )

        XCTAssertEqual(confirmation, "Added 2 songs from “For All Kings” to “Workout”.")
        let adds = recorder.all.filter { $0.path == "/jellyfin/Playlists/workout/Items" && $0.method == "POST" }
        XCTAssertEqual(adds.first?.values(for: "ids"), ["t1", "t2"])
    }

    func testAReadOnlyPlaylistRefusesTheAdd() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            if request.url?.path == "/jellyfin/Playlists/workout/Users/user-id" {
                return (response, Data(#"{"UserId":"user-id","CanEdit":false}"#.utf8))
            }
            return (response, playlistsPayload(ids: ["workout"]))
        }
        let client = TestFixtures.stubbedClient()
        let store = PlaylistStore()
        store.configure(client: client)
        await awaitEventually { !store.isLoading }

        await expectError(.actionFailed(JellyfinError.playlistReadOnly.userFacingMessage)) {
            _ = try await SiriLibraryActions.add(
                .song(self.songEntity()), to: self.playlistEntity(), client: client, playlists: store
            )
        }
    }

    /// The synthetic playlists have no server-side counterpart to add to.
    func testASyntheticPlaylistIsNotADestination() async throws {
        await expectError(.itemUnavailable) {
            _ = try await SiriLibraryActions.add(
                .song(self.songEntity()),
                to: PlaylistEntity(id: FavouriteSongsPlaylist.id),
                client: TestFixtures.stubbedClient(),
                playlists: PlaylistStore()
            )
        }
    }

    func testAPlaylistCannotBeAddedToAnotherPlaylist() async throws {
        await expectError(.actionFailed("A playlist can't be added to another playlist.")) {
            _ = try await SiriLibraryActions.add(
                .playlist(self.playlistEntity()), to: self.playlistEntity(),
                client: TestFixtures.stubbedClient(), playlists: PlaylistStore()
            )
        }
    }

    // MARK: - Affinity

    func testLovingASongFavouritesItOnTheServer() async throws {
        let recorder = stubFavouriteWrites()
        let client = TestFixtures.stubbedClient()
        let favourites = FavouriteStore()
        favourites.configure(client: client)

        let confirmation = try await SiriLibraryActions.updateAffinity(
            .like, of: .song(songEntity()), client: client, favourites: favourites, bans: BanStore()
        )

        XCTAssertEqual(confirmation, "Added “Whiplash” to your favourites.")
        XCTAssertTrue(favourites.isFavourite(TestFixtures.item(id: "song-1")))
        XCTAssertEqual(recorder.all.map(\.method), ["POST"])
        XCTAssertEqual(recorder.all.first?.path, "/jellyfin/UserFavoriteItems/song-1")
    }

    func testLovingAnAlreadyLovedSongSaysSoWithoutWriting() async throws {
        let recorder = stubFavouriteWrites()
        let client = TestFixtures.stubbedClient()
        let favourites = FavouriteStore()
        favourites.configure(client: client)
        let loved = SongEntity(item: TestFixtures.item(id: "song-1", name: "Whiplash", isFavourite: true), artworkURL: nil)

        let confirmation = try await SiriLibraryActions.updateAffinity(
            .like, of: .song(loved), client: client, favourites: favourites, bans: BanStore()
        )

        XCTAssertEqual(confirmation, "“Whiplash” is already in your favourites.")
        XCTAssertTrue(recorder.all.isEmpty)
    }

    func testBanningASongSendsTheBanToTheBackend() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (
                try emptyResponse(for: request, statusCode: 201),
                Data(#"{"Items":{},"Success":true,"AlreadyBanned":false}"#.utf8)
            )
        }
        let bans = configuredBanStore()

        let confirmation = try await SiriLibraryActions.updateAffinity(
            .dislike, of: .song(songEntity()), client: TestFixtures.stubbedClient(), favourites: FavouriteStore(), bans: bans
        )

        XCTAssertEqual(confirmation, "Banned “Whiplash” from your generated playlists.")
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(recorder.all.first?.method, "POST")
        XCTAssertEqual(recorder.all.first?.path, "/ban")
        XCTAssertEqual(recorder.all.first?.formValue(for: "itemID"), "song-1")
        XCTAssertEqual(bans.banOutcome?.succeeded, true)
    }

    func testBanningWithoutABackendRefuses() async throws {
        await expectError(.backendUnavailable) {
            _ = try await SiriLibraryActions.updateAffinity(
                .dislike, of: .song(self.songEntity()),
                client: TestFixtures.stubbedClient(), favourites: FavouriteStore(), bans: BanStore()
            )
        }
    }

    func testAPlaylistCannotBeBanned() async throws {
        await expectError(.actionFailed("Playlists can't be banned.")) {
            _ = try await SiriLibraryActions.updateAffinity(
                .dislike, of: .playlist(self.playlistEntity()),
                client: TestFixtures.stubbedClient(), favourites: FavouriteStore(), bans: self.configuredBanStore()
            )
        }
    }

    func testUnsetClearsTheFavouriteAndTheBan() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            if request.url?.path == "/ban" {
                return (response, Data(#"{"Items":{},"Success":true}"#.utf8))
            }
            return (response, Data(#"{"Key":"k"}"#.utf8))
        }
        let client = TestFixtures.stubbedClient()
        let favourites = FavouriteStore()
        favourites.configure(client: client)
        let loved = SongEntity(item: TestFixtures.item(id: "song-1", name: "Whiplash", isFavourite: true), artworkURL: nil)

        let confirmation = try await SiriLibraryActions.updateAffinity(
            .unset, of: .song(loved), client: client, favourites: favourites, bans: configuredBanStore()
        )

        XCTAssertEqual(confirmation, "Cleared your like and ban for “Whiplash”.")
        XCTAssertFalse(favourites.isFavourite(TestFixtures.item(id: "song-1")))
        XCTAssertEqual(recorder.all.filter { $0.path == "/jellyfin/UserFavoriteItems/song-1" }.map(\.method), ["DELETE"])
        XCTAssertEqual(recorder.all.filter { $0.path == "/ban" }.map(\.method), ["DELETE"])
    }

    /// A default-playback sentinel names the user's setting, not a track
    /// the server holds.
    func testADefaultPlaybackSentinelIsNotALibraryItem() async throws {
        await expectError(.itemUnavailable) {
            _ = try await SiriLibraryActions.updateAffinity(
                .like, of: .song(DefaultPlaybackPlaylist.songEntity(setting: nil)),
                client: TestFixtures.stubbedClient(), favourites: FavouriteStore(), bans: BanStore()
            )
        }
    }

    // MARK: - Helpers

    private static let editablePermission = Data(#"{"UserId":"user-id","CanEdit":true}"#.utf8)

    private func songEntity() -> SongEntity {
        SongEntity(item: TestFixtures.item(id: "song-1", name: "Whiplash"), artworkURL: nil)
    }

    private func playlistEntity() -> PlaylistEntity {
        PlaylistEntity(item: TestFixtures.item(id: "workout", name: "Workout", type: .playlist), artworkURL: nil)
    }

    /// The playlist list, the edit permission and the add itself, as the
    /// server answers them for an editable "Workout".
    private func stubPlaylistWire(_ recorder: RequestRecorder) {
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            switch request.url?.path {
            case "/jellyfin/Items":
                return (response, playlistsPayload(ids: ["workout"]))
            case "/jellyfin/Playlists/workout/Users/user-id":
                return (response, Self.editablePermission)
            default:
                return (response, Data())
            }
        }
    }

    @discardableResult
    private func stubFavouriteWrites() -> RequestRecorder {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Key":"k"}"#.utf8))
        }
        return recorder
    }

    /// A store pointed at the stubbed backend for a signed-in, registered
    /// account, exactly as ``BanStoreTests`` builds one.
    private func configuredBanStore() -> BanStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let store = BanStore()
        store.configure(
            userID: "user-id",
            address: "https://backend.example.com",
            registered: true,
            deviceInfo: TestFixtures.deviceInfo,
            sessionConfiguration: configuration
        )
        return store
    }

    /// Asserts the work throws the spoken form of `expected` — the error
    /// Siri would hear, compared by its localized resource.
    private func expectError(
        _ expected: SiriIntentError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as AppIntentError {
            XCTAssertEqual(error.localizedStringResource, expected.localizedStringResource, file: file, line: line)
        } catch {
            XCTFail("Expected an AppIntentError, got \(error)", file: file, line: line)
        }
    }
}
#endif