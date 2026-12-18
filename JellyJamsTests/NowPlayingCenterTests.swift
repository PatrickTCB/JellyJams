import CoreGraphics
import MediaPlayer
import XCTest
#if os(iOS)
import AppIntents
import _MediaPlayer_AppIntents
#endif
@testable import JellyJams

/// The Now Playing dictionary is what tvOS renders in Control Centre's tile
/// and the idle-time overlay, and what Continuity reads to publish the iPhone
/// lock-screen card. These tests pin the keys that classify the playback as
/// audio — a dictionary missing them is exactly the failure where music
/// plays but the system shows nothing for it.
@MainActor
final class NowPlayingCenterTests: XCTestCase {
    override func tearDown() {
        NowPlayingCenter.shared.clear()
        super.tearDown()
    }

    func testUpdatePublishesTheAudioMediaTypes() {
        NowPlayingCenter.shared.update(
            item: TestFixtures.item(id: "song-1", name: "Whiplash"),
            queueIndex: 0,
            queueCount: 1,
            source: nil,
            isPlaying: true,
            currentTime: 12,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: true,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "Whiplash")
        XCTAssertEqual(
            info?[MPNowPlayingInfoPropertyMediaType] as? UInt,
            MPNowPlayingInfoMediaType.audio.rawValue,
            "tvOS classifies the Now Playing card by this key"
        )
        XCTAssertEqual(
            info?[MPMediaItemPropertyMediaType] as? UInt,
            MPMediaType.music.rawValue,
            "Continuity reads the legacy key for the iPhone lock-screen card"
        )
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.0)
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 12)
    }

    func testPausedPlaybackPublishesAZeroRate() {
        NowPlayingCenter.shared.update(
            item: TestFixtures.item(id: "song-1", name: "Whiplash"),
            queueIndex: 0,
            queueCount: 1,
            source: nil,
            isPlaying: false,
            currentTime: 12,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: true,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0.0)
    }

    func testClearRemovesTheNowPlayingInfo() {
        NowPlayingCenter.shared.update(
            item: TestFixtures.item(id: "song-1", name: "Whiplash"),
            queueIndex: 0,
            queueCount: 1,
            source: nil,
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: false,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        NowPlayingCenter.shared.clear()

        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }

    /// The lock-screen title used to vanish for good after a burst of skips.
    /// The artwork load patches the Now Playing dictionary asynchronously; it
    /// once read the centre back, and during rapid track swaps the system can
    /// have cleared `nowPlayingInfo` to nil by then — so the patch published an
    /// artwork-only dictionary and dropped the title. The load must patch the
    /// last dictionary *we* published instead, which always carries the title.
    func testArtworkLoadKeepsTheTitleWhenTheSystemClearsNowPlayingInfo() async {
        // A cache hit makes the artwork load apply synchronously inside its
        // spawned task, so the clear below lands before the patch runs — the
        // exact interleaving a burst of skips produces.
        let artworkURL = URL(string: "https://example.com/artwork/\(UUID().uuidString).jpg")!
        ImageCache.shared.set(Self.image(side: 64), for: artworkURL)

        NowPlayingCenter.shared.update(
            item: TestFixtures.item(id: "song-1", name: "Whiplash"),
            queueIndex: 0,
            queueCount: 1,
            source: nil,
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: artworkURL,
            canGoNext: true,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        // Stand in for the system clearing the centre mid-skip.
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        // Let the artwork load's task run and apply its patch.
        for _ in 0..<50 {
            if MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil { break }
            await Task.yield()
        }

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "Whiplash")
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork])
    }

    /// The queue position, the track's server identity and its disc/genre
    /// metadata ride along with the title so the system's Now Playing surfaces
    /// can place the track in its collection.
    func testUpdatePublishesQueueAndTrackIdentity() {
        var track = TestFixtures.item(id: "song-1", name: "Whiplash")
        track.albumID = "album-1"
        track.parentIndexNumber = 2
        track.genres = ["Metalcore", "Metal"]
        NowPlayingCenter.shared.update(
            item: track,
            queueIndex: 3,
            queueCount: 10,
            source: nil,
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: true,
            canGoPrevious: true,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 3)
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 10)
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, "song-1")
        XCTAssertEqual(
            info?[MPNowPlayingInfoCollectionIdentifier] as? String,
            "album-1",
            "With no named source the track's album is the collection"
        )
        XCTAssertEqual(info?[MPMediaItemPropertyDiscNumber] as? Int, 2)
        XCTAssertEqual(info?[MPMediaItemPropertyGenre] as? String, "Metalcore")
    }

    /// A listen started from a playlist belongs to that playlist, not to the
    /// albums its tracks happen to come from.
    func testPlaylistSourceIsThePlayingCollection() {
        var track = TestFixtures.item(id: "song-1", name: "Whiplash")
        track.albumID = "album-1"
        NowPlayingCenter.shared.update(
            item: track,
            queueIndex: 0,
            queueCount: 1,
            source: TestFixtures.item(id: "playlist-1", type: .playlist),
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: false,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPNowPlayingInfoCollectionIdentifier] as? String, "playlist-1")
    }

    #if os(iOS)
    /// The App Intents entities behind the card: the playing song, its album
    /// and artists, and the playlist the listen started from — the context
    /// Siri needs to resolve "this song" against the app's entities.
    func testUpdatePublishesAppEntityIdentifiers() throws {
        var track = TestFixtures.item(id: "song-1", name: "Whiplash")
        track.albumID = "album-1"
        track.artistItems = [NameIDPair(id: "artist-1", name: "Architects")]
        NowPlayingCenter.shared.update(
            item: track,
            queueIndex: 0,
            queueCount: 1,
            source: TestFixtures.item(id: "playlist-1", type: .playlist),
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: false,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let expected = try [
            entityIdentifier(SongEntity.self, "song-1"),
            entityIdentifier(AlbumEntity.self, "album-1"),
            entityIdentifier(ArtistEntity.self, "artist-1"),
            entityIdentifier(PlaylistEntity.self, "playlist-1"),
        ]
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier], expected)
    }

    /// A listen started from an artist page carries that artist even when the
    /// track credits others — a compilation's track still belongs to the
    /// artist the listener asked for.
    func testArtistSourceJoinsTheAppEntityIdentifiers() throws {
        var track = TestFixtures.item(id: "song-1", name: "Whiplash")
        track.artistItems = [NameIDPair(id: "artist-1", name: "Architects")]
        NowPlayingCenter.shared.update(
            item: track,
            queueIndex: 0,
            queueCount: 1,
            source: TestFixtures.item(id: "artist-2", type: .musicArtist),
            isPlaying: true,
            currentTime: 0,
            duration: 240,
            artworkURL: nil,
            localArtworkURL: nil,
            canGoNext: false,
            canGoPrevious: false,
            isFavourite: false,
            isShuffled: false,
            repeatMode: .repeatNone
        )

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let identifiers = try XCTUnwrap(info?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier])
        let sourceArtist = try entityIdentifier(ArtistEntity.self, "artist-2")
        XCTAssertTrue(identifiers.contains(sourceArtist))
    }

    private func entityIdentifier<E: AppEntity>(_ type: E.Type, _ id: String) throws -> MPAppEntityIdentifier where E.ID == String {
        try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier: EntityIdentifier(for: type, identifier: id)))
    }
    #endif

    // MARK: - Helpers

    /// A solid-colour image for seeding the cache, like ``ImageCacheTests``.
    private static func image(side: Int) -> PlatformImage {
        let context = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return PlatformImage(decodedCGImage: context.makeImage()!)
    }
}
