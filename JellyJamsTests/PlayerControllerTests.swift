#if os(iOS)
import UIKit
#endif
import XCTest
@testable import JellyJams

@MainActor
final class PlayerControllerTests: XCTestCase {
    #if os(iOS)
    private var defaultsSuites: [String] = []

    override func tearDown() {
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites = []
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "PlayerControllerTests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private struct DecodedSavedState: Decodable {
        struct Entry: Decodable {
            let id: UUID
            let itemId: String
        }
        let queue: [Entry]
        let currentIndex: Int?
        let currentTime: Double
        let isShuffled: Bool
        let repeatMode: RepeatMode
        let listenId: UUID?
    }

    private func savedState(in defaults: UserDefaults) throws -> DecodedSavedState? {
        guard let data = defaults.data(forKey: "jellyjams.playbackState") else { return nil }
        return try JSONDecoder().decode(DecodedSavedState.self, from: data)
    }

    /// The resume point goes with everything else a server sign-out forgets:
    /// a fresh install has nothing to resume.
    func testForgettingEverythingDropsTheSavedPlaybackState() {
        let defaults = makeIsolatedDefaults()
        defaults.set(Data("stale".utf8), forKey: "jellyjams.playbackState")

        PlayerController(defaults: defaults).forgetEverything()

        XCTAssertNil(defaults.object(forKey: "jellyjams.playbackState"))
    }

    func testStartingAndChangingTracksSavesPlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.offlineClient())

        player.play([
            TestFixtures.item(id: "a"),
            TestFixtures.item(id: "b"),
            TestFixtures.item(id: "c"),
        ])
        var state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["a", "b", "c"])
        XCTAssertEqual(state.currentIndex, 0)
        XCTAssertEqual(state.currentTime, 0)

        player.next()
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.currentIndex, 1)

        player.play(atQueueIndex: 2)
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.currentIndex, 2)

        player.previous()
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.currentIndex, 1)
    }

    func testSeekSavesPlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.offlineClient())
        let track = BaseItemDto(id: "a", name: "Song", runTimeTicks: Ticks.ticks(fromSeconds: 180), type: .audio)

        player.play([track])
        player.seek(to: 42.5)

        let state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.currentIndex, 0)
        XCTAssertEqual(state.currentTime, 42.5, accuracy: 0.001)
    }

    func testQueueEditsSavePlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        player.playNext(TestFixtures.item(id: "x"))
        var state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["a", "x", "b"])
        XCTAssertEqual(state.currentIndex, 0)

        player.addToQueue([TestFixtures.item(id: "y")])
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["a", "x", "b", "y"])

        player.moveQueue(fromOffsets: IndexSet(integer: 0), toOffset: 2)
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["x", "a", "b", "y"])
        XCTAssertEqual(state.currentIndex, 1)

        player.removeFromQueue(atOffsets: IndexSet(integer: 2))
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["x", "a", "y"])
        XCTAssertEqual(state.currentIndex, 1)

        player.clearUpcoming()
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["x", "a"])
        XCTAssertEqual(state.currentIndex, 1)

        player.toggleShuffle()
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertTrue(state.isShuffled)

        player.cycleRepeatMode()
        state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.repeatMode, .repeatAll)
    }

    func testPauseSavesPlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])
        player.clock.currentTime = 17
        defaults.removeObject(forKey: "jellyjams.playbackState")

        player.pause()

        let state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.currentTime, 17, accuracy: 0.001)
    }

    func testDidEnterBackgroundNotificationSavesPlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        var player: PlayerController? = PlayerController(defaults: defaults)
        player?.configure(client: TestFixtures.offlineClient())
        player?.play([TestFixtures.item(id: "a")])
        player?.clock.currentTime = 25
        defaults.removeObject(forKey: "jellyjams.playbackState")

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        let state = try XCTUnwrap(savedState(in: defaults))
        XCTAssertEqual(state.queue.map(\.itemId), ["a"])
        XCTAssertEqual(state.currentTime, 25, accuracy: 0.001)

        // Observer tears down with the controller.
        player = nil
        defaults.removeObject(forKey: "jellyjams.playbackState")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertNil(defaults.object(forKey: "jellyjams.playbackState"))
    }

    func testClearQueueDeletesSavedPlaybackState() throws {
        let defaults = makeIsolatedDefaults()
        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.offlineClient())

        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        XCTAssertNotNil(try savedState(in: defaults))

        player.clearQueue()
        XCTAssertNil(defaults.object(forKey: "jellyjams.playbackState"))

        // Reaching the end of the queue clears it too.
        player.play([TestFixtures.item(id: "a")])
        XCTAssertNotNil(try savedState(in: defaults))
        player.next()
        XCTAssertNil(defaults.object(forKey: "jellyjams.playbackState"))
    }

    func testSupersededLaunchRestoreDoesNotDeleteNewQueuesSavedState() async throws {
        let defaults = makeIsolatedDefaults()
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "old", type: "Audio")]))
        }
        URLProtocolStub.responseDelay = { _ in 0.15 }

        do {
            let oldPlayer = PlayerController(defaults: defaults)
            oldPlayer.configure(client: TestFixtures.offlineClient())
            oldPlayer.play([TestFixtures.item(id: "old")])
            XCTAssertEqual(try savedState(in: defaults)?.queue.map(\.itemId), ["old"])
        }

        let player = PlayerController(defaults: defaults)
        player.configure(client: TestFixtures.stubbedClient())
        player.restorePlaybackState()

        // Start a brand-new listen before the restore fetch completes.
        player.play([TestFixtures.item(id: "new")])
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["new"])
        XCTAssertEqual(try savedState(in: defaults)?.queue.map(\.itemId), ["new"])
    }

    func testPeriodicSaveRunsEveryTwoSecondsDuringPlayback() throws {
        let defaults = makeIsolatedDefaults()
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let player = PlayerController(defaults: defaults, now: { currentDate })
        player.configure(client: TestFixtures.offlineClient())

        player.play([BaseItemDto(id: "a", name: "Song", runTimeTicks: Ticks.ticks(fromSeconds: 180), type: .audio)])
        XCTAssertEqual(try savedState(in: defaults)?.currentTime, 0)

        // Sub-2s ticks while playing do not rewrite the saved state.
        currentDate.addTimeInterval(0.5)
        player.clock.currentTime = 0.5
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime, 0)

        currentDate.addTimeInterval(1.0)
        player.clock.currentTime = 1.5
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime, 0)

        // At 2.0s elapsed since the last save, a periodic save writes the new position.
        currentDate.addTimeInterval(0.5)
        player.clock.currentTime = 2.0
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 2.0, accuracy: 0.001)

        // Another 1.5s later is still inside the 2s cooldown.
        currentDate.addTimeInterval(1.5)
        player.clock.currentTime = 3.5
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 2.0, accuracy: 0.001)

        // At 4.0s (2s after the previous save), it persists again.
        currentDate.addTimeInterval(0.5)
        player.clock.currentTime = 4.0
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 4.0, accuracy: 0.001)

        // An explicit seek saves immediately and restarts the 2s interval.
        currentDate.addTimeInterval(0.5)
        player.seek(to: 30.0)
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 30.0, accuracy: 0.001)

        currentDate.addTimeInterval(1.5)
        player.clock.currentTime = 31.5
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 30.0, accuracy: 0.001)

        // Periodic saves stand down while paused.
        player.pause()
        currentDate.addTimeInterval(10.0)
        player.clock.currentTime = 99.0
        player.savePlaybackStateIfDue()
        XCTAssertEqual(try savedState(in: defaults)?.currentTime ?? -1, 31.5, accuracy: 0.001)
    }
    #endif

    func testDuplicateTracksKeepDistinctQueueIdentity() {
        let player = PlayerController()
        let track = TestFixtures.item(id: "duplicate-track")

        player.addToQueue([track, track])

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["duplicate-track", "duplicate-track"])
        XCTAssertNotEqual(player.queue[0].id, player.queue[1].id)

        player.removeFromQueue(atOffsets: IndexSet(integer: 0))

        XCTAssertEqual(player.queue.count, 1)
        XCTAssertEqual(player.queue[0].item.id, "duplicate-track")
    }

    func testPlayNextInsertsWholeCollectionAfterCurrentTrackInOrder() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        XCTAssertEqual(player.currentIndex, 0)

        player.playNext([TestFixtures.item(id: "x"), TestFixtures.item(id: "y")])

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "x", "y", "b"])
    }

    func testPlayNextStartsPlaybackWhenTheQueueIsEmpty() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())

        player.playNext([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertEqual(player.currentIndex, 0)
    }

    func testPlayNextIgnoresNonAudioItems() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])

        player.playNext([TestFixtures.item(id: "album", type: .musicAlbum)])

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a"])
    }

    func testClearUpcomingRemovesTracksAfterCurrentAndKeepsPlaying() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([
            TestFixtures.item(id: "a"),
            TestFixtures.item(id: "b"),
            TestFixtures.item(id: "c"),
            TestFixtures.item(id: "d"),
        ])
        player.play(atQueueIndex: 1)
        XCTAssertEqual(player.currentIndex, 1)

        player.clearUpcoming()

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertEqual(player.currentIndex, 1)
    }

    func testClearUpcomingClearsWholeQueueWhenCurrentIsLast() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        player.play(atQueueIndex: 1)
        XCTAssertEqual(player.currentIndex, 1)

        player.clearUpcoming()

        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentIndex)
    }

    func testTheLockScreenHeartTogglesTheCurrentTracksFavourite() async throws {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: 200), Data(#"{"Key":"k"}"#.utf8))
        }
        defer { URLProtocolStub.handler = nil }

        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let favourites = FavouriteStore()
        favourites.configure(client: TestFixtures.stubbedClient())
        player.configure(favourites: favourites)

        let track = TestFixtures.item(id: "a", isFavourite: false)
        player.play([track])
        XCTAssertFalse(player.isCurrentItemFavourite)

        player.toggleFavourite()
        for _ in 0 ..< 400 {
            if !favourites.isBusy(track) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertTrue(player.isCurrentItemFavourite)
        XCTAssertTrue(favourites.isFavourite(track))
    }

    func testResumeAndTogglePlayPauseDoNothingWhenTheQueueIsEmpty() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())

        player.resume()
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.queue.isEmpty)

        player.togglePlayPause()
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.queue.isEmpty)
    }
}
