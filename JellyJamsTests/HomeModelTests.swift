import Foundation
import XCTest
@testable import JellyJams

/// A playlists payload with real names, as the mixtape split reads. A free
/// function rather than a test-class member: the stub handler runs on a
/// URLSession thread, which a `@MainActor` static would trap.
private func playlistsPayload(names: [String]) -> Data {
    let items = names
        .map { #"{"Id":"pl-\#($0)","Name":"\#($0)","Type":"Playlist"}"# }
        .joined(separator: ",")
    return Data(#"{"Items":[\#(items)],"TotalRecordCount":\#(names.count),"StartIndex":0}"#.utf8)
}

/// A tracks payload carrying each track's album id, as the most-played
/// query answers. Free function for the same reason as ``playlistsPayload``.
private func tracksPayload(_ tracks: [(id: String, albumId: String)]) -> Data {
    let items = tracks
        .map { #"{"Id":"\#($0.id)","Name":"\#($0.id)","Type":"Audio","AlbumId":"\#($0.albumId)"}"# }
        .joined(separator: ",")
    return Data(#"{"Items":[\#(items)],"TotalRecordCount":\#(tracks.count),"StartIndex":0}"#.utf8)
}

/// Covers the home model's reload: every refresh fetches all of the home
/// screen's server-backed sections — recent albums, frequently played albums
/// and the mixtape quick links — so a refresh leaves every section fresh,
/// while a failed request keeps that section's last good data.
@MainActor
final class HomeModelTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUp() {
        super.setUp()
        suiteName = "HomeModelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        URLProtocolStub.handler = nil
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A preferences store with a backend registered (so the mixtape split
    /// exists), or without one when `registered` is false.
    private func preferences(registered: Bool = true) -> PreferencesStore {
        let store = PreferencesStore(defaults: defaults)
        if registered {
            store.recordRegistration(address: "https://backend.example.net", suffix: "_automatic", playlist: "Server Mix")
        }
        return store
    }

    /// Serves a small library: `recent` albums by DateCreated, `tracks` (track
    /// id to album id) by PlayCount, `albums` by id, and `playlists` as the
    /// whole playlist list the mixtape split reads.
    ///
    /// `nonisolated` so the handler closure stays off the main actor: the
    /// stub calls it on a URLSession thread, and a MainActor-isolated
    /// closure would trap there.
    nonisolated private func stubLibrary(
        recent: [String] = [],
        tracks: [(id: String, albumId: String)] = [],
        albums: [String] = [],
        playlists: [String] = []
    ) {
        URLProtocolStub.handler = { request in
            func values(_ name: String) -> [String] {
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .filter { $0.name == name }
                    .compactMap(\.value) ?? []
            }
            let types = values("includeItemTypes")
            let payload: Data
            let ids = values("ids")
            if !ids.isEmpty {
                let wanted = Set(ids)
                payload = itemsPayload(albums.filter { wanted.contains($0) }.map { ($0, "MusicAlbum") })
            } else if types.contains("Playlist") {
                payload = playlistsPayload(names: playlists)
            } else if types.contains("Audio") {
                payload = tracksPayload(tracks)
            } else if types.contains("MusicAlbum") {
                payload = itemsPayload(recent.map { ($0, "MusicAlbum") })
            } else {
                payload = emptyItemsPayload
            }
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }
    }

    private func ids(_ items: [BaseItemDto]) -> [String] {
        items.compactMap(\.id)
    }

    func testAReloadFetchesEverySection() async {
        stubLibrary(
            recent: ["recent-1", "recent-2"],
            tracks: [("track-1", "top-1"), ("track-2", "top-2")],
            albums: ["top-1", "top-2"],
            playlists: ["Chill_automatic", "Focus_automatic", "Plain Playlist"]
        )
        let model = HomeModel()

        await model.reload(using: TestFixtures.stubbedRepository(), preferences: preferences())

        XCTAssertEqual(ids(model.latest.recentAlbums), ["recent-1", "recent-2"])
        XCTAssertEqual(ids(model.latest.topAlbums), ["top-1", "top-2"])
        // Only the backend-named playlists are mixtapes, name-sorted.
        XCTAssertEqual(model.mixtapes.map { $0.name ?? "" }, ["Chill_automatic", "Focus_automatic"])
    }

    /// A refresh must replace what an earlier one fetched — that is what
    /// makes the data on the home screen fresh rather than merely loaded.
    func testANewReloadReplacesEverySection() async {
        stubLibrary(
            recent: ["old-recent"],
            tracks: [("track-old", "old-top")],
            albums: ["old-top"],
            playlists: ["Old_automatic"]
        )
        let model = HomeModel()
        let repository = TestFixtures.stubbedRepository()
        let preferences = preferences()
        await model.reload(using: repository, preferences: preferences)
        XCTAssertEqual(ids(model.latest.recentAlbums), ["old-recent"])
        XCTAssertEqual(ids(model.latest.topAlbums), ["old-top"])
        XCTAssertEqual(model.mixtapes.map { $0.name ?? "" }, ["Old_automatic"])

        stubLibrary(
            recent: ["new-recent"],
            tracks: [("track-new", "new-top")],
            albums: ["new-top"],
            playlists: ["New_automatic", "Plain Playlist"]
        )
        await model.reload(using: repository, preferences: preferences)

        XCTAssertEqual(ids(model.latest.recentAlbums), ["new-recent"])
        XCTAssertEqual(ids(model.latest.topAlbums), ["new-top"])
        XCTAssertEqual(model.mixtapes.map { $0.name ?? "" }, ["New_automatic"])
    }

    /// A failed request keeps the section's last good data rather than
    /// blanking it — but a later successful refresh still replaces it.
    func testAFailedRequestKeepsTheLastGoodSection() async {
        stubLibrary(
            recent: ["kept-recent"],
            tracks: [("track-1", "kept-top")],
            albums: ["kept-top"],
            playlists: ["Kept_automatic"]
        )
        let model = HomeModel()
        let repository = TestFixtures.stubbedRepository()
        let preferences = preferences()
        await model.reload(using: repository, preferences: preferences)

        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 500), Data())
        }
        await model.reload(using: repository, preferences: preferences)

        XCTAssertEqual(ids(model.latest.recentAlbums), ["kept-recent"])
        XCTAssertEqual(ids(model.latest.topAlbums), ["kept-top"])
        XCTAssertEqual(model.mixtapes.map { $0.name ?? "" }, ["Kept_automatic"])
    }

    /// Without a backend registration there is no mixtape rule, so the quick
    /// links are cleared while the album rows still load.
    func testAReloadWithoutABackendClearsMixtapesButKeepsTheAlbumRows() async {
        stubLibrary(
            recent: ["recent-1"],
            tracks: [("track-1", "top-1")],
            albums: ["top-1"],
            playlists: ["Whatever_automatic"]
        )
        let model = HomeModel()

        await model.reload(using: TestFixtures.stubbedRepository(), preferences: preferences(registered: false))

        XCTAssertTrue(model.mixtapes.isEmpty)
        XCTAssertEqual(ids(model.latest.recentAlbums), ["recent-1"])
        XCTAssertEqual(ids(model.latest.topAlbums), ["top-1"])
    }
}
