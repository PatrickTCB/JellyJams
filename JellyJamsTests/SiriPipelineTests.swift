#if os(iOS) || os(tvOS)
import Intents
import XCTest
@testable import JellyJams

/// ``SiriCandidate`` is the shared pipeline's currency: its display strings
/// must read the same way the schema entities' do, so a request sounds the
/// same whichever Siri path answered it.
final class SiriCandidateTests: XCTestCase {
    func testASongCandidateTakesItsTitleAndArtistFromTheItem() {
        let candidate = SiriCandidate(
            item: BaseItemDto(
                artists: ["Architects"],
                id: "song-1",
                name: "Whiplash",
                type: .audio
            ),
            kind: .song,
            artworkURL: nil
        )

        XCTAssertEqual(candidate.id, "song-1")
        XCTAssertEqual(candidate.title, "Whiplash")
        XCTAssertEqual(candidate.subtitle, "Architects")
    }

    func testAnAlbumCandidateTakesItsAlbumArtistFromTheItem() {
        let candidate = SiriCandidate(
            item: BaseItemDto(
                albumArtist: "Architects",
                id: "album-1",
                name: "For All Kings",
                type: .musicAlbum
            ),
            kind: .album,
            artworkURL: nil
        )

        XCTAssertEqual(candidate.title, "For All Kings")
        XCTAssertEqual(candidate.subtitle, "Architects")
    }

    func testArtistAndPlaylistCandidatesCarryNoSubtitle() {
        let artist = SiriCandidate(item: BaseItemDto(id: "artist-1", name: "Architects", type: .musicArtist), kind: .artist, artworkURL: nil)
        let playlist = SiriCandidate(item: BaseItemDto(id: "playlist-1", name: "Top 40", type: .playlist), kind: .playlist, artworkURL: nil)

        XCTAssertNil(artist.subtitle)
        XCTAssertNil(playlist.subtitle)
        XCTAssertEqual(artist.title, "Architects")
        XCTAssertEqual(playlist.title, "Top 40")
    }

    func testASyntheticCandidateKeepsItsIdentityWithoutAnItem() {
        let candidate = FavouriteSongsPlaylist.candidate()

        XCTAssertEqual(candidate.id, FavouriteSongsPlaylist.id)
        XCTAssertEqual(candidate.kind, .playlist)
        XCTAssertEqual(candidate.title, FavouriteSongsPlaylist.title)
        XCTAssertNil(candidate.item)
    }
}

/// The hand-off contract between the tvOS intent handler and the app's
/// scene: the request snapshot the scene takes from the delivered activity —
/// intent first, userInfo as the fallback.
final class SiriMediaRequestTests: XCTestCase {
    private func makeSearch(
        name: String?,
        artist: String? = nil,
        album: String? = nil,
        mediaType: INMediaItemType = .unknown
    ) -> INMediaSearch {
        INMediaSearch(
            mediaType: mediaType,
            sortOrder: .unknown,
            mediaName: name,
            artistName: artist,
            albumName: album,
            genreNames: nil,
            moodNames: nil,
            releaseDate: nil,
            reference: .unknown,
            mediaIdentifier: nil
        )
    }

    private func makeActivity(userInfo: [String: Any]? = nil) -> NSUserActivity {
        let activity = NSUserActivity(activityType: SiriMediaRequest.activityType)
        activity.userInfo = userInfo
        return activity
    }

    private func makeIntent(
        search: INMediaSearch?,
        itemIdentifier: String?,
        playShuffled: Bool? = nil,
        playbackRepeatMode: INPlaybackRepeatMode = .unknown,
        playbackQueueLocation: INPlaybackQueueLocation = .unknown
    ) -> INPlayMediaIntent {
        let items = itemIdentifier.map {
            [INMediaItem(identifier: $0, title: "Stand-in", type: .unknown, artwork: nil)]
        }
        return INPlayMediaIntent(
            mediaItems: items,
            mediaContainer: nil,
            playShuffled: playShuffled,
            playbackRepeatMode: playbackRepeatMode,
            resumePlayback: nil,
            playbackQueueLocation: playbackQueueLocation,
            playbackSpeed: nil,
            mediaSearch: search
        )
    }

    func testAConcreteIdentifierPlaysDirectly() {
        let intent = makeIntent(search: nil, itemIdentifier: "server-item-1")

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertEqual(request.concreteIdentifier, "server-item-1")
        XCTAssertNil(request.name)
    }

    func testTheUserInfoFallbackCarriesTheSearchWhenNoIntentArrives() {
        let intent = makeIntent(
            search: makeSearch(name: "Whiplash", artist: "Architects", mediaType: .song),
            itemIdentifier: nil
        )
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertEqual(request.name, "Whiplash")
        XCTAssertEqual(request.artist, "Architects")
        XCTAssertEqual(request.mediaType, .song)
        XCTAssertNil(request.concreteIdentifier)
    }

    func testTheUserInfoFallbackCarriesTheResolvedIdentifier() {
        let intent = makeIntent(search: nil, itemIdentifier: "server-item-1")
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertEqual(request.concreteIdentifier, "server-item-1")
    }

    func testTheIntentWinsOverTheUserInfoCopy() {
        let intent = makeIntent(search: makeSearch(name: "From the intent"), itemIdentifier: nil)
        let fallback = makeIntent(search: makeSearch(name: "From the fallback"), itemIdentifier: nil)

        let request = SiriMediaRequest(
            intent: intent,
            userInfo: SiriMediaRequest.userInfo(for: fallback)
        )

        XCTAssertEqual(request.name, "From the intent")
    }

    func testAnEmptyRequestCarriesNothing() {
        let request = SiriMediaRequest(intent: makeIntent(search: nil, itemIdentifier: nil), userInfo: nil)

        XCTAssertNil(request.name)
        XCTAssertNil(request.artist)
        XCTAssertNil(request.mediaType)
        XCTAssertNil(request.concreteIdentifier)
        XCTAssertFalse(request.shuffleRequested)
        XCTAssertFalse(request.repeatRequested)
        XCTAssertNil(request.queueLocation)
    }

    func testShuffleRequestedFromIntent() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playShuffled: true)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertTrue(request.shuffleRequested)
    }

    func testShuffleNotRequestedWhenPlayShuffledIsNil() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playShuffled: nil)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertFalse(request.shuffleRequested)
    }

    func testShuffleNotRequestedWhenPlayShuffledIsFalse() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playShuffled: false)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertFalse(request.shuffleRequested)
    }

    func testRepeatRequestedFromIntentAll() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackRepeatMode: .all)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertTrue(request.repeatRequested)
    }

    func testRepeatRequestedFromIntentOne() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackRepeatMode: .one)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertTrue(request.repeatRequested)
    }

    func testRepeatNotRequestedFromIntentNone() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackRepeatMode: .none)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertFalse(request.repeatRequested)
    }

    func testRepeatNotRequestedFromIntentUnknown() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackRepeatMode: .unknown)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertFalse(request.repeatRequested)
    }

    func testQueueLocationNextFromIntent() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .next)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertEqual(request.queueLocation, .next)
    }

    func testQueueLocationLaterMapsToTail() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .later)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertEqual(request.queueLocation, .tail)
    }

    func testQueueLocationNowMeansReplaceQueue() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .now)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertNil(request.queueLocation)
    }

    func testQueueLocationUnknownMeansReplaceQueue() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .unknown)

        let request = SiriMediaRequest(intent: intent, userInfo: nil)

        XCTAssertNil(request.queueLocation)
    }

    func testUserInfoRoundTripsShuffle() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playShuffled: true)
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertTrue(request.shuffleRequested)
    }

    func testUserInfoRoundTripsRepeat() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackRepeatMode: .all)
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertTrue(request.repeatRequested)
    }

    func testUserInfoRoundTripsQueueLocationNext() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .next)
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertEqual(request.queueLocation, .next)
    }

    func testUserInfoRoundTripsQueueLocationTail() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .later)
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertEqual(request.queueLocation, .tail)
    }

    func testUserInfoOmitsQueueLocationWhenReplacingQueue() {
        let intent = makeIntent(search: nil, itemIdentifier: "item-1", playbackQueueLocation: .now)
        let activity = makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent))

        let request = SiriMediaRequest(activity: activity)

        XCTAssertNil(request.queueLocation)
    }

    func testIntentPlaybackAttributesWinOverUserInfo() {
        let intent = makeIntent(
            search: nil,
            itemIdentifier: "item-1",
            playShuffled: true,
            playbackRepeatMode: .all,
            playbackQueueLocation: .next
        )
        let fallback = makeIntent(
            search: nil,
            itemIdentifier: "item-1",
            playShuffled: false,
            playbackRepeatMode: .none,
            playbackQueueLocation: .later
        )

        let request = SiriMediaRequest(
            intent: intent,
            userInfo: SiriMediaRequest.userInfo(for: fallback)
        )

        XCTAssertTrue(request.shuffleRequested)
        XCTAssertTrue(request.repeatRequested)
        XCTAssertEqual(request.queueLocation, .next)
    }

    func testAlbumRequestFallsBackToAlbumNameWhenMediaNameIsNil() {
        let search = makeSearch(name: nil, artist: "Queen", album: "Greatest Hits", mediaType: .album)
        let request = SiriMediaRequest(intent: makeIntent(search: search, itemIdentifier: nil), userInfo: nil)

        XCTAssertEqual(request.name, "Greatest Hits")
        XCTAssertEqual(request.artist, "Queen")
        XCTAssertEqual(request.mediaType, .album)

        let intent = makeIntent(search: search, itemIdentifier: nil)
        let fromUserInfo = SiriMediaRequest(activity: makeActivity(userInfo: SiriMediaRequest.userInfo(for: intent)))
        XCTAssertEqual(fromUserInfo.name, "Greatest Hits")
        XCTAssertEqual(fromUserInfo.artist, "Queen")
    }
}

/// Classic Siri (`MediaIntentHandler`) resolution: verifies that `INMediaSearch`
/// fields — especially `artistName` — narrow the library search rather than
/// being dropped.
@MainActor
final class MediaIntentHandlerTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    private func installStub(responses: @escaping (RecordedRequest) -> Data) {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), responses(RecordedRequest(request)))
        }
    }

    private func summarize(_ candidates: [SiriCandidate]) -> [String] {
        candidates.map { "\($0.kind.rawValue):\($0.id)" }
    }

    func testAlbumRequestScopesToTheRequestedArtist() async throws {
        installStub { request in
            if request.values(for: "includeItemTypes").first == "MusicArtist",
               request.value(for: "searchTerm") == "Queen" {
                return itemsPayload([(id: "queen-id", type: "MusicArtist")])
            }
            if request.values(for: "includeItemTypes").first == "MusicAlbum",
               request.value(for: "searchTerm") == "Greatest Hits" {
                if request.values(for: "albumArtistIds") == ["queen-id"] {
                    return itemsPayload([(id: "queen-greatest-hits", type: "MusicAlbum")])
                }
                // Without artist scoping, another artist's Greatest Hits would come back first.
                return itemsPayload([
                    (id: "elton-greatest-hits", type: "MusicAlbum"),
                    (id: "queen-greatest-hits", type: "MusicAlbum"),
                ])
            }
            return emptyItemsPayload
        }

        let results = try await MediaIntentHandler.found(
            mediaType: .album,
            name: "Greatest Hits",
            artist: "Queen",
            client: TestFixtures.stubbedClient()
        )

        XCTAssertEqual(summarize(results), ["album:queen-greatest-hits"])
    }

    func testAlbumRequestReturnsNoMatchWhenArtistDoesNotHaveThatAlbum() async throws {
        installStub { request in
            if request.values(for: "includeItemTypes").first == "MusicArtist",
               request.value(for: "searchTerm") == "Queen" {
                return itemsPayload([(id: "queen-id", type: "MusicArtist")])
            }
            if request.values(for: "includeItemTypes").first == "MusicAlbum",
               request.values(for: "albumArtistIds").isEmpty {
                return itemsPayload([(id: "elton-greatest-hits", type: "MusicAlbum")])
            }
            return emptyItemsPayload
        }

        let results = try await MediaIntentHandler.found(
            mediaType: .album,
            name: "Greatest Hits",
            artist: "Queen",
            client: TestFixtures.stubbedClient()
        )

        XCTAssertTrue(results.isEmpty, "Must not play another artist's Greatest Hits")
    }

    func testArtistOnlyAlbumRequestReturnsAlbumsByThatArtist() async throws {
        installStub { request in
            if request.values(for: "includeItemTypes").first == "MusicArtist",
               request.value(for: "searchTerm") == "Queen" {
                return itemsPayload([(id: "queen-id", type: "MusicArtist")])
            }
            if request.values(for: "includeItemTypes").first == "MusicAlbum",
               request.values(for: "albumArtistIds") == ["queen-id"] {
                XCTAssertNil(request.value(for: "searchTerm"))
                return itemsPayload([(id: "queen-album", type: "MusicAlbum")])
            }
            return emptyItemsPayload
        }

        let results = try await MediaIntentHandler.found(
            mediaType: .album,
            name: nil,
            artist: "Queen",
            client: TestFixtures.stubbedClient()
        )

        XCTAssertEqual(summarize(results), ["album:queen-album"])
    }

    func testArtistOnlySongRequestReturnsSongsByThatArtist() async throws {
        installStub { request in
            if request.values(for: "includeItemTypes").first == "MusicArtist",
               request.value(for: "searchTerm") == "Architects" {
                return itemsPayload([(id: "architects-id", type: "MusicArtist")])
            }
            if request.values(for: "includeItemTypes").first == "Audio",
               request.values(for: "artistIds") == ["architects-id"] {
                XCTAssertNil(request.value(for: "searchTerm"))
                return itemsPayload([(id: "architects-song", type: "Audio")])
            }
            return emptyItemsPayload
        }

        let results = try await MediaIntentHandler.found(
            mediaType: .song,
            name: nil,
            artist: "Architects",
            client: TestFixtures.stubbedClient()
        )

        XCTAssertEqual(summarize(results), ["song:architects-song"])
    }

    func testWhitespaceOnlyNameWithArtistTreatsRequestAsArtistSearch() async throws {
        installStub { request in
            if request.values(for: "includeItemTypes").first == "MusicArtist",
               request.value(for: "searchTerm") == "Queen" {
                return itemsPayload([(id: "queen-id", type: "MusicArtist")])
            }
            return emptyItemsPayload
        }

        let results = try await MediaIntentHandler.found(
            mediaType: .unknown,
            name: "   ",
            artist: "Queen",
            client: TestFixtures.stubbedClient()
        )

        XCTAssertEqual(summarize(results), ["artist:queen-id"])
    }
}
#endif
