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

    /// A reorder names the moved entries and the anchor they land in front
    /// of; a block moving to the end names no anchor. The playing track is
    /// followed by identity, exactly as a local drag would leave it.
    func testMoveQueueMovesTheNamedEntries() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b"), TestFixtures.item(id: "c")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        let entryIDs = player.queue.map(\.id)

        // Drag the playing track to the end.
        await handover.apply(HandoverControl(action: .moveQueue, entryIds: [entryIDs[0]], destinationEntryId: nil))
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["b", "c", "a"])
        XCTAssertEqual(player.currentItem?.id, "a", "The playing track is followed, not the slot")
        XCTAssertEqual(player.currentIndex, 2)

        // Drag it back in front of the first entry, by anchor.
        await handover.apply(HandoverControl(action: .moveQueue, entryIds: [entryIDs[0]], destinationEntryId: entryIDs[1]))
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b", "c"])
        XCTAssertEqual(player.currentItem?.id, "a")
        XCTAssertEqual(player.currentIndex, 0)
    }

    /// A move naming entries the source no longer has moves nothing; an
    /// anchor that has since gone reads as a move to the end.
    func testMoveQueueToleratesAQueueThatMovedOn() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b"), TestFixtures.item(id: "c")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        let entryIDs = player.queue.map(\.id)

        await handover.apply(HandoverControl(action: .moveQueue, entryIds: [UUID()], destinationEntryId: nil))
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b", "c"])

        await handover.apply(HandoverControl(action: .moveQueue, entryIds: [entryIDs[0]], destinationEntryId: UUID()))
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["b", "c", "a"])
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

    /// A drag encodes as the moved entry ids plus the anchor they land in
    /// front of — nil when the block moves to the end. The anchor is read
    /// off the snapshot's queue, so the command names entries, not offsets.
    func testMonitorMapsMoveToEntryIdsAndAnchor() async throws {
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

        // Drag the first entry to the end: no anchor.
        monitor.moveQueue(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        // Drag the last entry to the front: anchored on the first.
        monitor.moveQueue(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        let settled = await awaitEventually { await recorder.commands.count >= 2 }
        XCTAssertTrue(settled)
        let commands = await recorder.commands
        let toEnd = commands.first { $0.action == .moveQueue && $0.destinationEntryId == nil }
        XCTAssertEqual(toEnd?.entryIds, [entryIDs[0]])
        let toFront = commands.first { $0.action == .moveQueue && $0.destinationEntryId != nil }
        XCTAssertEqual(toFront?.entryIds, [entryIDs[2]])
        XCTAssertEqual(toFront?.destinationEntryId, entryIDs[0])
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

    // MARK: - Open network control

    /// A source playing locally with its API up, on its own preferences
    /// suite so the open flag never leaks onward.
    private func makeAdvertisingSource(open: Bool) async throws -> (PlayerController, HandoverService, UInt16) {
        let preferences = makePreferences(registered: false)
        preferences.allowsNetworkControl = open
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient(), preferences: preferences)
        let up = await awaitEventually { handover.server?.port != nil }
        XCTAssertTrue(up, "The source must advertise with a local listen")
        let port = try XCTUnwrap(handover.server?.port)
        return (player, handover, port)
    }

    /// An unauthenticated request, the way a peer that presents no credential
    /// asks: plain URLSession, no Authorization header.
    private func unauthenticatedRequest(path: String, port: UInt16, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 5
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// The feature itself: with control opened to the network, reading the
    /// session and applying commands ask for no credential at all.
    func testOpenSourceServesSessionAndControlWithoutCredentials() async throws {
        let (player, handover, port) = try await makeAdvertisingSource(open: true)
        defer { handover.endMonitoring() }

        let (data, sessionResponse) = try await URLSession.shared.data(for: unauthenticatedRequest(path: "/session", port: port))
        XCTAssertEqual((sessionResponse as? HTTPURLResponse)?.statusCode, 200)
        let snapshot = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
        XCTAssertEqual(snapshot.queue.compactMap(\.itemId), ["a"])

        let pause = try JSONEncoder().encode(HandoverControl(action: .pause))
        let (_, controlResponse) = try await URLSession.shared.data(
            for: unauthenticatedRequest(path: "/control", port: port, method: "POST", body: pause)
        )
        XCTAssertEqual((controlResponse as? HTTPURLResponse)?.statusCode, 204)
        XCTAssertFalse(player.isPlaying, "The unauthenticated command still drives the player")
    }

    /// While the flag is off, nothing is relaxed: an unauthenticated peer is
    /// refused on both routes, exactly as before.
    func testClosedSourceRefusesUnauthenticatedSessionAndControl() async throws {
        let (_, handover, port) = try await makeAdvertisingSource(open: false)
        defer { handover.endMonitoring() }

        let (_, sessionResponse) = try await URLSession.shared.data(for: unauthenticatedRequest(path: "/session", port: port))
        XCTAssertEqual((sessionResponse as? HTTPURLResponse)?.statusCode, 401)

        let pause = try JSONEncoder().encode(HandoverControl(action: .pause))
        let (_, controlResponse) = try await URLSession.shared.data(
            for: unauthenticatedRequest(path: "/control", port: port, method: "POST", body: pause)
        )
        XCTAssertEqual((controlResponse as? HTTPURLResponse)?.statusCode, 401)
    }

    /// The feature end to end: a drag on the monitoring device reorders the
    /// source's own queue, and the playing track stays the playing track.
    func testMonitorReorderLandsOnTheSource() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio"), (id: "c", type: "Audio")]))
        }
        let preferences = makePreferences(registered: false)
        preferences.allowsNetworkControl = true
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b"), TestFixtures.item(id: "c")])
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient(), preferences: preferences)
        let up = await awaitEventually { handover.server?.port != nil }
        XCTAssertTrue(up, "The source must advertise with a local listen")
        let port = try XCTUnwrap(handover.server?.port)
        defer { handover.endMonitoring() }

        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.stubbedClient(),
            token: "token",
            downloads: nil,
            pollInterval: .seconds(30)
        ) {}
        monitor.start()
        defer { monitor.stop() }
        let populated = await awaitEventually { monitor.queue.count == 3 }
        XCTAssertTrue(populated)

        // Drag the first entry to the end of the queue.
        monitor.moveQueue(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        let moved = await awaitEventually { player.queue.compactMap(\.item.id) == ["b", "c", "a"] }
        XCTAssertTrue(moved, "The drag must reorder the source's own queue")
        XCTAssertEqual(player.currentItem?.id, "a", "The playing track is followed, not the slot")
    }

    /// The handover is never opened: `/takeover` moves the listen to the
    /// asking device, so it keeps the same-user check even while session and
    /// control answer anyone — no credential, another account's credential,
    /// and this account's credential, in turn.
    func testOpenSourceStillLimitsTakeoverToTheSameUser() async throws {
        // The verifying server is a real loopback socket: the token probe
        // builds its own loading system, so a URLProtocol stub would not
        // reach it.
        let (verifier, verifierPort, answer) = try await startVerifier()
        defer { verifier.cancel() }
        let client = JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(verifierPort)")!,
            deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        )
        let preferences = makePreferences(registered: false)
        preferences.allowsNetworkControl = true
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])
        let handover = makeHandover(player: player, client: client, preferences: preferences)
        let up = await awaitEventually { handover.server?.port != nil }
        XCTAssertTrue(up)
        let port = try XCTUnwrap(handover.server?.port)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        defer { handover.endMonitoring() }

        // No credential at all: refused.
        let (_, anonymous) = try await URLSession.shared.data(
            for: unauthenticatedRequest(path: "/takeover", port: port, method: "POST")
        )
        XCTAssertEqual((anonymous as? HTTPURLResponse)?.statusCode, 401)

        // Another account's token, verified by the server as that account:
        // refused even though the source is open.
        answer.userId = "other-user"
        let foreign = try await HandoverHTTPClient.post(endpoint: endpoint, path: "/takeover", token: "other-token")
        XCTAssertEqual(foreign.status, 401)

        // This account's own token: the handover lands as always.
        answer.userId = "user-id"
        let own = try await HandoverHTTPClient.post(endpoint: endpoint, path: "/takeover", token: "my-token")
        XCTAssertEqual(own.status, 200)
        let snapshot = try JSONDecoder().decode(HandoverSnapshot.self, from: own.body)
        XCTAssertEqual(snapshot.queue.compactMap(\.itemId), ["a"])
    }

    /// The account a loopback verifier answers `/Users/Me` as, switchable
    /// between requests; lock-protected because the listener's queue reads
    /// it while the test writes it.
    private final class VerifierAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "user-id"
        var userId: String {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    /// A loopback stand-in for the verifying Jellyfin server: `GET /Users/Me`
    /// answers as whichever account the answer holds, everything else `{}`.
    private func startVerifier() async throws -> (NWListener, UInt16, VerifierAnswer) {
        let answer = VerifierAnswer()
        let listener = try NWListener(using: .tcp)
        let ready = XCTestExpectation(description: "verifier ready")
        listener.stateUpdateHandler = { state in
            if state == .ready { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            let queue = DispatchQueue(label: "handover.tests.verifier.conn")
            final class Buffer: @unchecked Sendable { var data = Data() }
            let buffer = Buffer()
            connection.start(queue: queue)
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    queue.async {
                        if let data { buffer.data.append(data) }
                        let text = String(decoding: buffer.data, as: UTF8.self)
                        if text.contains("\r\n\r\n") {
                            let body = text.contains("/Users/Me") ? #"{"Id":"\#(answer.userId)"}"# : "{}"
                            let response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
                            connection.send(content: response, completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                        } else if isComplete || error != nil {
                            connection.cancel()
                        } else {
                            receive()
                        }
                    }
                }
            }
            receive()
        }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        return (listener, listener.port!.rawValue, answer)
    }

    /// "Move playback session here" is same-user only: following another
    /// account's open device offers no move, and asking for one anyway sends
    /// nothing — the button the player hides has no behaviour behind it.
    func testMovingHereIsUnavailableForAnotherUsersDevice() async throws {
        actor PathRecorder {
            var paths: [String] = []
            func record(_ path: String) { paths.append(path) }
        }
        let recorder = PathRecorder()
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a"])
        let source = HandoverHTTPServer { request in
            await recorder.record(request.path)
            if request.path == "/session", let data = try? JSONEncoder().encode(snapshot) {
                return .json(data)
            }
            return .notFound
        }
        let port = try await source.start()
        defer { source.stop() }

        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, client: TestFixtures.offlineClient())
        let foreign = HandoverDevice(
            id: "source-1",
            name: "Someone Else's iPhone",
            deviceClass: "iphone",
            userFingerprint: HandoverIdentity.userFingerprint(userId: "another-user"),
            sessionId: "listen-1",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        handover.publish(discovered: [foreign])
        handover.select(foreign)
        XCTAssertNotNil(handover.monitor, "Following an open device is allowed")
        XCTAssertFalse(handover.canMovePlaybackHere)

        handover.movePlaybackHere()
        try await Task.sleep(for: .milliseconds(300))
        let paths = await recorder.paths
        XCTAssertFalse(paths.contains("/takeover"), "A refused move must not reach the source")

        // The same account's device offers the move as always.
        let own = HandoverDevice(
            id: "source-2",
            name: "My iPhone",
            deviceClass: "iphone",
            userFingerprint: HandoverIdentity.userFingerprint(userId: "user-id"),
            sessionId: "listen-2",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        handover.publish(discovered: [foreign, own])
        handover.select(own)
        XCTAssertTrue(handover.canMovePlaybackHere)

        handover.endMonitoring()
        XCTAssertFalse(handover.canMovePlaybackHere, "No monitor, no move")
    }
}
