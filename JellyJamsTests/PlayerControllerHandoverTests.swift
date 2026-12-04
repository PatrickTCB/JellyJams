import Network
import XCTest
@testable import JellyJams

@MainActor
final class PlayerControllerHandoverTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    override func tearDown() async throws {
        HandoverKeys.configured = nil
        URLProtocolStub.handler = nil
        try await super.tearDown()
    }

    func testSnapshotCarriesTheWholeListen() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        let snapshot = try XCTUnwrap(player.handoverSnapshot())
        XCTAssertEqual(snapshot.queue.compactMap(\.itemId), ["a", "b"])
        XCTAssertEqual(snapshot.queue.map(\.entryId), player.queue.map(\.id))
        XCTAssertEqual(snapshot.currentIndex, 0)
        XCTAssertTrue(snapshot.isPlaying)
        XCTAssertEqual(snapshot.v, HandoverIdentity.protocolVersion)
        XCTAssertEqual(snapshot.currentTitle, "a")
        XCTAssertFalse(snapshot.deviceClass.isEmpty)
        XCTAssertNil(snapshot.infiniteQueueEnabled, "No preferences wired: nothing to publish")
    }

    /// The switch the controller side lights by: the source publishes its
    /// own preference, and withholds it entirely while no backend is
    /// registered — a stale-looking switch is worse than none.
    func testSnapshotCarriesTheInfiniteQueueSwitch() throws {
        let suite = "PlayerControllerHandoverTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let registered = PreferencesStore(defaults: defaults)
        registered.recordRegistration(address: "https://backend.example.net", suffix: "_jams", playlist: "Server Mix")
        registered.infiniteQueueEnabled = true
        defer { withExtendedLifetime(registered) {} }

        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.configure(preferences: registered)
        player.play([TestFixtures.item(id: "a")])
        XCTAssertEqual(try XCTUnwrap(player.handoverSnapshot()).infiniteQueueEnabled, true)

        // The same choice with nothing registered behind it reads as no switch.
        let unregistered = PreferencesStore(defaults: UserDefaults(suiteName: suite + ".bare")!)
        unregistered.infiniteQueueEnabled = true
        defer {
            UserDefaults(suiteName: suite + ".bare")?.removePersistentDomain(forName: suite + ".bare")
            withExtendedLifetime(unregistered) {}
        }
        let bare = PlayerController()
        bare.configure(client: TestFixtures.offlineClient())
        bare.configure(preferences: unregistered)
        bare.play([TestFixtures.item(id: "a")])
        XCTAssertNil(try XCTUnwrap(bare.handoverSnapshot()).infiniteQueueEnabled)
    }

    func testSnapshotIsNilWithNothingLoaded() {
        XCTAssertNil(PlayerController().handoverSnapshot())
    }

    func testTakeoverSnapshotPausesAndKeepsTheQueue() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        let snapshot = try XCTUnwrap(player.handoverTakeoverSnapshot())
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.queue.count, 2)
        XCTAssertEqual(snapshot.currentIndex, 0)
        // The source keeps its own listen — merely paused.
        XCTAssertEqual(player.currentItem?.id, "a")
    }

    func testAdoptingASnapshotReplacesTheQueueAndResumesThePosition() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "old")])

        let entryIDs = [UUID(), UUID()]
        let snapshot = TestFixtures.handoverSnapshot(
            queueIDs: ["a", "b"],
            entryIDs: entryIDs,
            currentIndex: 1,
            currentTime: 42,
            isPlaying: false
        )
        await player.takeOver(snapshot)

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertEqual(player.queue.map(\.id), entryIDs)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.clock.currentTime, 42, accuracy: 0.5)
        XCTAssertFalse(player.isPlaying)
    }

    func testAdoptingAPlayingSnapshotPlays() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())

        await player.takeOver(TestFixtures.handoverSnapshot(queueIDs: ["a"], isPlaying: true))
        XCTAssertTrue(player.isPlaying)
    }

    func testAbandoningForMonitoringClearsEverything() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])
        #if os(iOS)
        let key = "jellyjams.playbackState"
        UserDefaults.standard.set(Data("stale".utf8), forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        #endif

        player.abandonForMonitoring()

        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentItem)
        XCTAssertFalse(player.isPlaying)
        #if os(iOS)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
        #endif
    }

    // MARK: - Router

    func testRouterServesTheMonitorWhileThereIsOne() async throws {
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        XCTAssertFalse(router.surface.isRemote)

        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: 9),
            lastActive: Date()
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil
        ) {}
        router.monitor = monitor
        XCTAssertTrue(router.surface.isRemote)

        router.monitor = nil
        XCTAssertFalse(router.surface.isRemote)
    }

    // MARK: - Service

    private func makeHandover(player: PlayerController, router: PlaybackRouter) -> HandoverService {
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        handover.configure(
            client: TestFixtures.offlineClient(),
            user: SessionStore.StoredUser(
                id: "user-id",
                name: "Tester",
                serverURL: URL(string: "http://127.0.0.1:9")!,
                serverName: nil
            ),
            deviceInfo: TestFixtures.deviceInfo
        )
        return handover
    }

    func testSelectingADeviceDitchesTheLocalListen() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])

        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()
        handover.select(device)

        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNotNil(handover.monitor)
        XCTAssertTrue(router.surface.isRemote)

        handover.endMonitoring()
        XCTAssertNil(router.monitor)
        XCTAssertFalse(router.surface.isRemote)
    }

    /// The idle rule: with nothing playing here, the most recently active
    /// discovered session is picked up on its own — the browse's order is
    /// the follow order.
    func testIdleDeviceFollowsTheMostRecentlyActiveSession() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        defer { handover.endMonitoring() }

        handover.publish(discovered: [
            TestFixtures.handoverDevice(id: "newer"),
            TestFixtures.handoverDevice(id: "older", lastActive: Date().addingTimeInterval(-60))
        ])

        XCTAssertEqual(handover.monitor?.device.id, "newer")
        XCTAssertTrue(router.surface.isRemote)
    }

    /// The menu's entry for this device: the followed session is let go and
    /// this device sits at its own empty player — and the browse listing a
    /// session again does not snap it back up.
    func testReturningToLocalEndsMonitoringAndHoldsTheIdleRuleOff() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()

        handover.publish(discovered: [device])
        XCTAssertNotNil(handover.monitor)

        handover.returnToLocal()

        XCTAssertNil(handover.monitor)
        XCTAssertFalse(router.surface.isRemote)
        XCTAssertTrue(handover.staysLocal)

        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor, "The hold keeps the session followed by nobody")

        handover.endMonitoring()
    }

    /// The hold is against the idle rule only: it answers a local listen,
    /// which owns the player while it runs and lifts the hold when it ends.
    func testALocalListenAnswersTheHold() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()

        handover.publish(discovered: [device])
        handover.returnToLocal()
        XCTAssertTrue(handover.staysLocal)

        player.play([TestFixtures.item(id: "a")])
        handover.publish(discovered: [device])
        XCTAssertFalse(handover.staysLocal)
        XCTAssertNil(handover.monitor, "Local playback takes precedence over following")

        // The listen ended — idle again, and the idle rule returns.
        player.clearQueue()
        handover.publish(discovered: [device])
        XCTAssertEqual(handover.monitor?.device.id, device.id)

        handover.endMonitoring()
    }
}
