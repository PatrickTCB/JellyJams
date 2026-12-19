#if os(iOS)
import XCTest
@testable import JellyJams

/// The default-playback sentinel now answers a library miss on every Siri
/// path, in whatever entity shape the path needs. These tests cover the
/// shaped stand-ins and their identifier rehydration — the half of the
/// miss contract that runs without a signed-in session. (The miss branch
/// inside each query's string search reads the shared session's client,
/// which tests leave signed out, so that half is exercised by the app
/// rather than here.)
final class DefaultPlaybackSentinelTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    func testTheShapedEntitiesCarryTheDefaultId() {
        XCTAssertEqual(DefaultPlaybackPlaylist.songEntity(setting: nil).id, DefaultPlaybackPlaylist.id)
        XCTAssertEqual(DefaultPlaybackPlaylist.albumEntity(setting: nil).id, DefaultPlaybackPlaylist.id)
        XCTAssertEqual(DefaultPlaybackPlaylist.artistEntity(setting: nil).id, DefaultPlaybackPlaylist.id)
        XCTAssertEqual(DefaultPlaybackPlaylist.entity(setting: nil).id, DefaultPlaybackPlaylist.id)
    }

    /// With no setting saved, the sentinel is named for what an unset
    /// default plays — the favourites shuffle.
    func testTheShapedEntitiesAreNamedForTheDefault() {
        XCTAssertEqual(DefaultPlaybackPlaylist.songEntity(setting: nil).title, FavouriteSongsPlaylist.title)
        XCTAssertEqual(DefaultPlaybackPlaylist.albumEntity(setting: nil).title, FavouriteSongsPlaylist.title)
        XCTAssertEqual(DefaultPlaybackPlaylist.artistEntity(setting: nil).name, FavouriteSongsPlaylist.title)
        XCTAssertEqual(DefaultPlaybackPlaylist.entity(setting: nil).title, FavouriteSongsPlaylist.title)
    }

    /// The system rehydrates entities by id between resolution and play;
    /// the sentinel has to resolve without a server in every shape, exactly
    /// like the synthetic playlists always have.
    func testRehydrationResolvesTheSentinelWithoutAServer() async throws {
        URLProtocolStub.handler = { request in
            XCTFail("The sentinel must not reach the network: \(request.url!)")
            return (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }

        let songs = try await SongQuery().entities(for: [DefaultPlaybackPlaylist.id])
        XCTAssertEqual(songs.map(\.id), [DefaultPlaybackPlaylist.id])

        let albums = try await AlbumQuery().entities(for: [DefaultPlaybackPlaylist.id])
        XCTAssertEqual(albums.map(\.id), [DefaultPlaybackPlaylist.id])

        let artists = try await ArtistQuery().entities(for: [DefaultPlaybackPlaylist.id])
        XCTAssertEqual(artists.map(\.id), [DefaultPlaybackPlaylist.id])

        let playlists = try await PlaylistQuery().entities(for: [DefaultPlaybackPlaylist.id])
        XCTAssertEqual(playlists.map(\.id), [DefaultPlaybackPlaylist.id])
    }
}
#endif
