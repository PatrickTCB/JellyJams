import Network
import XCTest
@testable import JellyJams

/// `POST /control` on both sides: the source applying a command to its own
/// player, and the monitor encoding a surface action into the right command.
@MainActor
final class HandoverControlTests: XCTestCase {
    private var server: HandoverHTTPServer?

    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    /// Names of the `UserDefaults` suites the source-side tests create,
    /// removed on the way out so a flipped preference never leaks onward.
    private var defaultsSuites: [String] = []

    override func tearDown() async throws {
        HandoverKeys.configured = nil
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites = []
        server?.stop()
        server = nil
        URLProtocolStub.handler = nil
        try await super.tearDown()
    }

    /// A preferences store on its own suite, optionally holding a backend
    /// registration — the state the Infinite Queue switch answers to.
    private func makePreferences(registered: Bool) -> PreferencesStore {
        let suite = "HandoverControlTests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let store = PreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        if registered {
            store.recordRegistration(address: "https://backend.example.net", suffix: "_jams", playlist: "Server Mix")
        }
        return store
    }

    private func makeHandover(
        player: PlayerController,
        client: JellyfinService,
        preferences: PreferencesStore = PreferencesStore()
    ) -> HandoverService {
        let router = PlaybackRouter(player: player)
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: preferences)
        handover.configure(
            client: client,
            user: SessionStore.StoredUser(
                id: "user-id",
                name: "Tester",
                serverURL: URL(string: "http://127.0.0.1:9")!,
                serverName: nil,
                serverId: "server-id"
            ),
            deviceInfo: TestFixtures.deviceInfo
        )
        return handover
    }

    // MARK: - Source applies commands

    func testTransportCommandsDriveThePlayer() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())

        XCTAssertTrue(player.isPlaying)
        await handover.apply(HandoverControl(action: .togglePlayPause))
        XCTAssertFalse(player.isPlaying)
        await handover.apply(HandoverControl(action: .play))
        XCTAssertTrue(player.isPlaying)
        await handover.apply(HandoverControl(action: .next))
        XCTAssertEqual(player.currentIndex, 1)
        await handover.apply(HandoverControl(action: .previous))
        XCTAssertEqual(player.currentIndex, 0)
    }

    func testPlayCommandDoesNothingWhenTheQueueIsEmpty() async {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())

        await handover.apply(HandoverControl(action: .play))

        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.queue.isEmpty)
    }

    func testRemoveNamesEntriesBySourceId() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b"), TestFixtures.item(id: "c")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        let secondEntry = player.queue[1].id

        await handover.apply(HandoverControl(action: .removeFromQueue, entryIds: [secondEntry]))

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "c"])
    }

    func testPlayAtJumpsToTheNamedEntry() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        let secondEntry = player.queue[1].id

        await handover.apply(HandoverControl(action: .playAt, entryId: secondEntry))

        XCTAssertEqual(player.currentIndex, 1)
    }

    func testAppendResolvesItemIdsAgainstTheServer() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "x", type: "Audio"), (id: "y", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "a")])
        let handover = makeHandover(player: player, client: TestFixtures.stubbedClient())

        await handover.apply(HandoverControl(action: .addToQueue, itemIds: ["x", "y"]))

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "x", "y"])
    }

    /// A new listen from the controlling device replaces the source's queue
    /// exactly as a local play would: the ids resolve against the source's
    /// own server, the named start position is honoured, and the collection
    /// anchor is kept.
    func testPlayItemsStartsANewListenOnTheSource() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "x", type: "Audio"), (id: "y", type: "Audio"), (id: "z", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "old")])
        let handover = makeHandover(player: player, client: TestFixtures.stubbedClient())

        await handover.apply(HandoverControl(
            action: .playItems,
            itemIds: ["x", "y", "z"],
            startIndex: 1,
            source: HandoverSource(id: "album-1", type: ItemType.musicAlbum.rawValue, name: "New Album")
        ))

        XCTAssertEqual(player.queue.compactMap(\.item.id), ["x", "y", "z"])
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.playbackSource?.id, "album-1")
        XCTAssertTrue(player.isPlaying)
    }

    func testPlayItemsCanStartShuffled() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "x", type: "Audio"), (id: "y", type: "Audio"), (id: "z", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let handover = makeHandover(player: player, client: TestFixtures.stubbedClient())

        await handover.apply(HandoverControl(action: .playItems, itemIds: ["x", "y", "z"], shuffled: true))

        XCTAssertEqual(Set(player.queue.compactMap(\.item.id)), Set(["x", "y", "z"]))
        XCTAssertTrue(player.isShuffled)
        XCTAssertEqual(player.currentIndex, 0)
    }

    /// The Infinite Queue command flips the *source's* own switch — the
    /// listening device's queue is the one that grows, on its own device.
    func testToggleInfiniteQueueFlipsTheSourcesPreference() async throws {
        let preferences = makePreferences(registered: true)
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.configure(preferences: preferences)
        player.play([TestFixtures.item(id: "a")])
        let handover = makeHandover(
            player: player,
            client: TestFixtures.offlineClient(),
            preferences: preferences
        )

        XCTAssertFalse(preferences.infiniteQueueEnabled)
        await handover.apply(HandoverControl(action: .toggleInfiniteQueue))
        XCTAssertTrue(preferences.infiniteQueueEnabled)
        await handover.apply(HandoverControl(action: .toggleInfiniteQueue))
        XCTAssertFalse(preferences.infiniteQueueEnabled)
    }

    /// With no backend registered there is nothing to switch, and a command
    /// for it is quietly refused — the snapshot would not offer the button
    /// either, so this is the wire answering a client that raced ahead.
    func testToggleInfiniteQueueNeedsARegisteredBackend() async throws {
        let preferences = makePreferences(registered: false)
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.configure(preferences: preferences)
        player.play([TestFixtures.item(id: "a")])
        let handover = makeHandover(
            player: player,
            client: TestFixtures.offlineClient(),
            preferences: preferences
        )

        await handover.apply(HandoverControl(action: .toggleInfiniteQueue))
        XCTAssertFalse(preferences.infiniteQueueEnabled)
    }

    // MARK: - Monitor encodes actions

    private func startRecordingSource() async throws -> (HandoverDevice, ControlRecorder) {
        let recorder = ControlRecorder()
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a", "b", "c"])
        let server = HandoverHTTPServer { request in
            if request.path == "/control",
               let command = try? JSONDecoder().decode(HandoverControl.self, from: request.body) {
                await recorder.record(command)
                return HandoverHTTPServer.Response(status: 204, body: Data())
            }
            if request.path == "/session", let data = try? JSONEncoder().encode(snapshot) {
                return .json(data)
            }
            return .notFound
        }
        self.server = server
        let port = try await server.start()
        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        return (device, recorder)
    }

    private func makeMonitor(
        device: HandoverDevice,
        client: JellyfinService = TestFixtures.offlineClient()
    ) -> RemotePlaybackMonitor {
        RemotePlaybackMonitor(
            device: device,
            client: client,
            token: "token",
            downloads: nil,
            pollInterval: .seconds(30)
        ) {}
    }

    func testMonitorSendsTransportCommands() async throws {
        let (device, recorder) = try await startRecordingSource()
        let monitor = makeMonitor(device: device)
        monitor.start()
        defer { monitor.stop() }

        monitor.togglePlayPause()
        monitor.next()
        monitor.previous()
        let settled = await awaitEventually { await recorder.commands.count >= 3 }
        XCTAssertTrue(settled)
        let actions = await recorder.commands.map(\.action)
        XCTAssertEqual(actions, [.togglePlayPause, .next, .previous])
    }

    func testMonitorMapsQueueEditsToEntryIds() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio"), (id: "c", type: "Audio")]))
        }
        let (device, recorder) = try await startRecordingSource()
        let monitor = makeMonitor(device: device, client: TestFixtures.stubbedClient())
        monitor.start()
        defer { monitor.stop() }
        // Let the first poll populate the queue so entry ids are known.
        let populated = await awaitEventually { monitor.queue.count == 3 }
        XCTAssertTrue(populated)
        let entryIDs = monitor.queue.map(\.id)

        monitor.removeFromQueue(atOffsets: IndexSet(integer: 1))
        monitor.play(atQueueIndex: 2)
        let settled = await awaitEventually { await recorder.commands.count >= 2 }
        XCTAssertTrue(settled)
        let commands = await recorder.commands
        XCTAssertEqual(commands.first { $0.action == .removeFromQueue }?.entryIds, [entryIDs[1]])
        XCTAssertEqual(commands.first { $0.action == .playAt }?.entryId, entryIDs[2])
    }

    func testMonitorSendsAppendItemIds() async throws {
        let (device, recorder) = try await startRecordingSource()
        let monitor = makeMonitor(device: device)
        monitor.start()
        defer { monitor.stop() }

        monitor.addToQueue([TestFixtures.item(id: "x"), TestFixtures.item(id: "y")])
        let settled = await awaitEventually { await recorder.commands.count >= 1 }
        XCTAssertTrue(settled)
        let command = await recorder.commands.first
        XCTAssertEqual(command?.action, .addToQueue)
        XCTAssertEqual(command?.itemIds, ["x", "y"])
    }

    func testMonitorSendsPlayItems() async throws {
        let (device, recorder) = try await startRecordingSource()
        let monitor = makeMonitor(device: device)
        monitor.start()
        defer { monitor.stop() }

        monitor.play(
            [TestFixtures.item(id: "x"), TestFixtures.item(id: "y")],
            startAt: 1,
            shuffled: true,
            source: TestFixtures.item(id: "album-1", type: .musicAlbum)
        )
        let settled = await awaitEventually { await recorder.commands.count >= 1 }
        XCTAssertTrue(settled)
        let command = await recorder.commands.first
        XCTAssertEqual(command?.action, .playItems)
        XCTAssertEqual(command?.itemIds, ["x", "y"])
        XCTAssertEqual(command?.startIndex, 1)
        XCTAssertEqual(command?.shuffled, true)
        XCTAssertEqual(command?.source, HandoverSource(id: "album-1", type: ItemType.musicAlbum.rawValue, name: "album-1"))
    }

    /// The behaviour the feature exists for: playing an album while
    /// controlling another device commands that device. The monitor stays
    /// up and the local player stays empty — playing here no longer ditches
    /// the monitored session.
    func testPlayingThroughTheRouterCommandsTheMonitoredDevice() async throws {
        let (device, recorder) = try await startRecordingSource()
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        handover.publish(discovered: [device])
        handover.select(device)
        XCTAssertNotNil(handover.monitor)

        handover.router.surface.play(
            [TestFixtures.item(id: "x")],
            source: TestFixtures.item(id: "album-1", type: .musicAlbum)
        )

        let settled = await awaitEventually { await recorder.commands.count >= 1 }
        XCTAssertTrue(settled)
        let command = await recorder.commands.first
        XCTAssertEqual(command?.action, .playItems)
        XCTAssertEqual(command?.itemIds, ["x"])
        XCTAssertNotNil(handover.monitor, "Playing an album must not ditch the monitored session")
        XCTAssertNil(player.currentItem, "The listen belongs to the controlled device, not this one")
        handover.endMonitoring()
    }

    func testMonitorSendsInfiniteQueueToggle() async throws {
        let (device, recorder) = try await startRecordingSource()
        let monitor = makeMonitor(device: device)
        monitor.start()
        defer { monitor.stop() }

        monitor.toggleInfiniteQueue()
        let settled = await awaitEventually { await recorder.commands.count >= 1 }
        XCTAssertTrue(settled)
        let command = await recorder.commands.first
        XCTAssertEqual(command?.action, .toggleInfiniteQueue)
    }
}
