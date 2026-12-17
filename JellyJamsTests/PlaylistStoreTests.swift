import Foundation
import XCTest
@testable import JellyJams

private let editablePermission = Data(#"{"UserId":"user-id","CanEdit":true}"#.utf8)

@MainActor
final class PlaylistStoreTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        super.tearDown()
    }

    func testConfiguringASessionLoadsPlaylists() async throws {
        stubPlaylists(["party", "chill"])
        let store = PlaylistStore()

        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        XCTAssertEqual(store.playlists.compactMap(\.id), ["party", "chill"])
        XCTAssertNil(store.errorMessage)
    }

    /// A user with no playlists yet must not re-request on every grid cell that
    /// scrolls into view: an empty result is still a completed load.
    func testEmptyResultIsCachedAndNotRefetchedByEveryMenu() async throws {
        let recorder = stubPlaylists([])
        let store = PlaylistStore()

        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        for _ in 0 ..< 25 { store.refreshIfNeeded() }
        try await waitForLoad(store)

        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertEqual(recorder.count(forPath: "/jellyfin/Items"), 1)
    }

    func testFailedLoadIsNotRetriedByEveryMenu() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 500), Data())
        }
        let store = PlaylistStore()

        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        for _ in 0 ..< 25 { store.refreshIfNeeded() }
        try await waitForLoad(store)

        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(recorder.count(forPath: "/jellyfin/Items"), 1)
    }

    func testEditAccessIsLazySharedAndRecheckedWhenSharesChange() async throws {
        let recorder = RequestRecorder()
        let path = "/jellyfin/Playlists/party/Users/user-id"
        URLProtocolStub.responseDelay = { $0.url?.path == path ? 0.05 : 0 }
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            let changed = recorder.count(forPath: "/jellyfin/Items") > 2
            if request.url?.path == path {
                let readOnly = Data(#"{"UserId":"user-id","CanEdit":false}"#.utf8)
                return (response, changed ? readOnly : editablePermission)
            }
            let tag = changed ? "changed" : "original"
            return (response, Data(#"{"Items":[{"Id":"party","Type":"Playlist","Etag":"\#(tag)"}]}"#.utf8))
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        let playlist = try XCTUnwrap(store.playlists.first)
        XCTAssertEqual(recorder.all.count, 1, "Signing in should fetch only the list")
        XCTAssertTrue(recorder.all[0].values(for: "fields").contains("Etag"))
        XCTAssertNil(store.editAccess(for: playlist))

        async let tile = store.checkEditPermission(id: "party")
        async let detail = store.checkEditPermission(id: "party")
        _ = try await (tile, detail)
        XCTAssertEqual(store.editAccess(for: playlist), .editable)
        store.refresh()
        try await waitForLoad(store)
        try await store.checkEditPermission(id: "party")
        XCTAssertEqual(recorder.count(forPath: path), 1)

        store.refresh()
        try await waitForLoad(store)
        try await store.checkEditPermission(id: "party")
        XCTAssertEqual(recorder.count(forPath: path), 2)
        XCTAssertEqual(store.editAccess(for: playlist), .readOnly)
    }

    func testReadOnlyPlaylistIsStillListedButRefusesWrites() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            let data = request.url?.path == "/jellyfin/Items" ? playlistsPayload(ids: ["mix"])
                : Data(#"{"UserId":"user-id","CanEdit":false}"#.utf8)
            return (try emptyResponse(for: request, statusCode: 200), data)
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        let writes: [() async throws -> Void] = [
            { try await store.add(itemIds: ["song"], toPlaylistWithId: "mix") },
            { try await store.removeFromPlaylist(playlistId: "mix", entryIds: ["entry"]) },
            { try await store.moveInPlaylist(playlistId: "mix", entryId: "entry", to: 0) },
            { try await store.setPublic(true, id: "mix") },
            { try await store.deletePlaylist(id: "mix") },
        ]
        for write in writes {
            do {
                try await write()
                XCTFail("A read-only playlist must refuse the write")
            } catch JellyfinError.playlistReadOnly { }
        }
        XCTAssertEqual(store.playlists.compactMap(\.id), ["mix"])
        XCTAssertEqual(recorder.all.map(\.method), ["GET", "GET"])
        XCTAssertEqual(store.playlistOutcome?.succeeded, false)
    }

    func testVisibilityUsesOpenAccessAndOnlyUpdatesIsPublic() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { @Sendable request in
            recorder.record(request)
            let response = try emptyResponse(for: request, statusCode: 200)
            switch request.url?.path {
            case "/jellyfin/Items": return (response, playlistsPayload(ids: ["party"]))
            case "/jellyfin/Playlists/party/Users/user-id": return (response, editablePermission)
            case "/jellyfin/Playlists/party":
                if request.httpMethod == "POST" {
                    return (try emptyResponse(for: request, statusCode: 204), Data())
                }
                let isPublic = recorder.all.contains { $0.method == "POST" }
                let json = #"{"OpenAccess":\#(isPublic),"ItemIds":["song"],"Shares":[{"UserId":"friend","CanEdit":true}]}"#
                return (response, Data(json.utf8))
            default: throw URLError(.badURL)
            }
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        for expected in [false, true] {
            let isPublic = try await store.isPublic(id: "party")
            XCTAssertEqual(isPublic, expected)
            try await store.setPublic(!isPublic, id: "party")
            let update = try XCTUnwrap(recorder.all.last)
            XCTAssertEqual(update.method, "POST")
            XCTAssertEqual(update.path, "/jellyfin/Playlists/party")
            let body = try JSONSerialization.jsonObject(with: update.body) as? [String: Bool]
            XCTAssertEqual(body, ["IsPublic": !expected], "Songs, name and explicit shares must be left alone")
            XCTAssertEqual(store.playlistOutcome?.succeeded, true)
        }
    }

    func testCreatingAPlaylistReloadsTheCache() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.url?.path == "/jellyfin/Playlists" {
                return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Id":"road-trip"}"#.utf8))
            }
            let existing = recorder.count(forPath: "/jellyfin/Items")
            let ids = existing <= 1 ? ["party"] : ["party", "road-trip"]
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ids))
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        XCTAssertEqual(store.playlists.compactMap(\.id), ["party"])

        try await store.createPlaylist(named: "Road Trip", itemIds: ["track-1"], isPublic: true)
        try await waitForLoad(store)

        let post = try XCTUnwrap(recorder.all.first { $0.method == "POST" })
        let body = try JSONSerialization.jsonObject(with: post.body) as? [String: Any]
        XCTAssertEqual(body?["IsPublic"] as? Bool, true)
        XCTAssertEqual(store.playlists.compactMap(\.id), ["party", "road-trip"])
    }

    func testDeletingAPlaylistReloadsTheCache() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.httpMethod == "DELETE" {
                return (try emptyResponse(for: request, statusCode: 204), Data())
            }
            if request.url?.path == "/jellyfin/Playlists/party/Users/user-id" {
                return (try emptyResponse(for: request, statusCode: 200), editablePermission)
            }
            let existing = recorder.count(forPath: "/jellyfin/Items")
            let ids = existing <= 1 ? ["party", "chill"] : ["chill"]
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ids))
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        XCTAssertEqual(store.playlists.compactMap(\.id), ["party", "chill"])

        try await store.deletePlaylist(id: "party")
        try await waitForLoad(store)

        XCTAssertEqual(store.playlists.compactMap(\.id), ["chill"])
    }

    /// The reload triggered by creating a playlist must supersede a list load
    /// that was already in flight, otherwise the older response lands last and
    /// hides the new playlist until the cache goes stale.
    func testCreatingAPlaylistSupersedesAnInFlightLoad() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.responseDelay = { request in
            request.url?.path == "/jellyfin/Items" ? 0.4 : 0
        }
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.url?.path == "/jellyfin/Playlists" {
                return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Id":"road-trip"}"#.utf8))
            }
            let ids = recorder.count(forPath: "/jellyfin/Items") <= 1
                ? ["party"]
                : ["party", "road-trip"]
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ids))
        }
        let store = PlaylistStore()

        store.configure(client: TestFixtures.stubbedClient())
        XCTAssertTrue(store.isLoading, "The initial load should still be in flight")
        try await store.createPlaylist(named: "Road Trip", itemIds: ["track-1"])
        try await waitForLoad(store)

        XCTAssertEqual(store.playlists.compactMap(\.id), ["party", "road-trip"])
        XCTAssertEqual(recorder.count(forPath: "/jellyfin/Items"), 2)
    }

    /// The server creates the playlist before the response can fail to parse,
    /// so a thrown error must still reconcile the cache.
    func testAFailedPlaylistCreationStillReconcilesTheCache() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.url?.path == "/jellyfin/Playlists" {
                return (try emptyResponse(for: request, statusCode: 200), Data("{}".utf8))
            }
            let ids = recorder.count(forPath: "/jellyfin/Items") <= 1
                ? ["party"]
                : ["party", "road-trip"]
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ids))
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        do {
            try await store.createPlaylist(named: "Road Trip", itemIds: ["track-1"])
            XCTFail("A creation response without an identifier should throw")
        } catch JellyfinError.missingItemIdentifier {
            // Expected.
        }
        try await waitForLoad(store)

        XCTAssertEqual(store.playlists.compactMap(\.id), ["party", "road-trip"])
    }

    func testCreatingAPlaylistRejectsABlankName() async throws {
        stubPlaylists(["party"])
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        do {
            try await store.createPlaylist(named: "   ", itemIds: ["track-1"])
            XCTFail("A blank playlist name should be rejected")
        } catch JellyfinError.emptyPlaylistName {
            // Expected.
        }
    }

    func testSigningOutClearsCachedPlaylistsWithoutSurfacingACancellation() async throws {
        stubPlaylists(["party"])
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        let playlist = try XCTUnwrap(store.playlists.first)
        try await store.checkEditPermission(id: "party")
        XCTAssertEqual(store.editAccess(for: playlist), .editable)

        store.configure(client: nil)

        XCTAssertNil(store.editAccess(for: playlist))
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.errorMessage)
    }

    /// A response belonging to a signed-out session must never repopulate the
    /// cache once a new session has taken over.
    func testALoadCancelledBySignOutCannotRepopulateTheCache() async throws {
        stubPlaylists(["party"])
        let store = PlaylistStore()

        store.configure(client: TestFixtures.stubbedClient())
        store.configure(client: nil)
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.errorMessage)
    }

    // MARK: - Write outcomes

    /// The root-hosted feedback reads the outcome each write records, and two
    /// identical results in a row stay distinct so the trigger changes — and
    /// fires — for every write.
    func testWritesRecordOutcomesThatAreAlwaysDistinct() async throws {
        stubPlaylists(["party"])
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)
        XCTAssertNil(store.playlistOutcome)

        try await store.add(itemIds: ["track-1"], toPlaylistWithId: "party")
        XCTAssertEqual(store.playlistOutcome?.succeeded, true)
        let firstSuccess = store.playlistOutcome

        try await store.add(itemIds: ["track-2"], toPlaylistWithId: "party")
        XCTAssertEqual(store.playlistOutcome?.succeeded, true)
        XCTAssertNotEqual(store.playlistOutcome, firstSuccess)
    }

    /// A refused write records a failure for the root-hosted feedback, and so
    /// does a refusal raised before the request — the guard's answer is the
    /// write's outcome too.
    func testARefusedWriteRecordsAFailureOutcome() async throws {
        URLProtocolStub.handler = { request in
            if request.httpMethod == "POST" {
                return (try emptyResponse(for: request, statusCode: 500), Data())
            }
            if request.url?.path == "/jellyfin/Playlists/party/Users/user-id" {
                return (try emptyResponse(for: request, statusCode: 200), editablePermission)
            }
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ["party"]))
        }
        let store = PlaylistStore()
        store.configure(client: TestFixtures.stubbedClient())
        try await waitForLoad(store)

        do {
            try await store.add(itemIds: ["track-1"], toPlaylistWithId: "party")
            XCTFail("A refused add should throw")
        } catch {
            // Expected.
        }
        XCTAssertEqual(store.playlistOutcome?.succeeded, false)

        do {
            try await store.createPlaylist(named: "   ", itemIds: [])
            XCTFail("A blank playlist name should be rejected")
        } catch JellyfinError.emptyPlaylistName {
            // Expected.
        }
        XCTAssertEqual(store.playlistOutcome?.succeeded, false)
    }

    // MARK: - Helpers

    @discardableResult
    private func stubPlaylists(_ ids: [String]) -> RequestRecorder {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            if request.url?.path.hasSuffix("/Users/user-id") == true {
                return (try emptyResponse(for: request, statusCode: 200), editablePermission)
            }
            return (try emptyResponse(for: request, statusCode: 200), playlistsPayload(ids: ids))
        }
        return recorder
    }

    private func waitForLoad(_ store: PlaylistStore, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0 ..< 400 {
            if !store.isLoading { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Playlist load never finished", file: file, line: line)
    }
}
