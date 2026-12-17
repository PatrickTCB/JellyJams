#if !os(tvOS)
import Network
import XCTest
@testable import JellyJams

/// The Handoff activity's handover payload: it rides alongside the anchored
/// item, parses back cleanly, and is absent for activities that predate it.
/// A continuation hands the payload to the handover service, which waits for
/// the sign-in wiring before reaching for the source's `POST /takeover` —
/// and adopts the live session when the source answers.
@MainActor
final class HandoffContinuationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    override func tearDown() async throws {
        HandoverKeys.configured = nil
        URLProtocolStub.handler = nil
        try await super.tearDown()
    }

    private func makeActivity() -> NSUserActivity {
        NSUserActivity(activityType: PlaybackHandoff.activityType)
    }

    func testPayloadRoundTripsAlongsideTheAnchor() {
        let activity = makeActivity()
        let target = TestFixtures.item(id: "album-1", type: .musicAlbum)
        let payload = PlaybackHandoff.HandoverPayload(serverFingerprint: "fps-123", userFingerprint: "fpu-123", instance: "instance-abc")

        PlaybackHandoff.configure(activity, target: target, handover: payload)

        XCTAssertEqual(PlaybackHandoff.handoverPayload(from: activity), payload)
        // The anchored item still travels — not for a modern receiver, but
        // so an older one keeps opening the listen the way it used to.
        XCTAssertEqual(activity.userInfo?["itemID"] as? String, "album-1")
        XCTAssertEqual(activity.userInfo?["itemType"] as? String, ItemType.musicAlbum.rawValue)
    }

    func testNoPayloadWhenNotProvided() {
        let activity = makeActivity()
        PlaybackHandoff.configure(activity, target: TestFixtures.item(id: "album-1", type: .musicAlbum))
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
    }

    func testPayloadWithoutAnchor() {
        let activity = makeActivity()
        let payload = PlaybackHandoff.HandoverPayload(serverFingerprint: "fps", userFingerprint: "fpu", instance: "inst")
        PlaybackHandoff.configure(activity, target: nil, handover: payload)
        XCTAssertEqual(PlaybackHandoff.handoverPayload(from: activity), payload)
        XCTAssertNil(activity.userInfo?["itemID"] as? String)
    }

    func testMalformedPayloadIsNil() {
        let activity = makeActivity()
        activity.userInfo = ["handoverServerFingerprint": "fps", "handoverUserFingerprint": "fpu"]  // missing instance
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
        activity.userInfo = ["handoverServerFingerprint": "", "handoverUserFingerprint": "fpu", "handoverInstance": "inst"]
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
        activity.userInfo = ["handoverServerFingerprint": "fps", "handoverUserFingerprint": "", "handoverInstance": "inst"]
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
        // A single-fingerprint build's activity carries no takeover identity.
        activity.userInfo = ["handoverFingerprint": "fp", "handoverInstance": "inst"]
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
    }

    /// A continuation from a different account must not adopt the session —
    /// the fingerprint guard rejects it before any discovery or network call.
    func testContinueHandoffRejectsADifferentAccount() async throws {
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        handover.configure(
            client: TestFixtures.offlineClient(),
            user: SessionStore.StoredUser(
                id: "user-id",
                name: "Tester",
                serverURL: URL(string: "http://127.0.0.1:9")!,
                serverName: nil,
                serverId: "server-id"
            ),
            deviceInfo: TestFixtures.deviceInfo
        )

        let foreign = PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: "server-id"),
            userFingerprint: "someone-elses-fingerprint",
            instance: "their-device"
        )
        let moved = await handover.continueHandoff(foreign)
        XCTAssertFalse(moved)
        XCTAssertTrue(player.queue.isEmpty)
    }

    /// The open-to-network setting loosens control, never the handover: a
    /// continuation from another account on the same server is still refused.
    func testContinueHandoffRejectsADifferentAccountEvenWhenOpen() async throws {
        let player = PlayerController()
        let handover = HandoverService(router: PlaybackRouter(player: player))
        let preferences = PreferencesStore()
        preferences.allowsNetworkControl = true
        handover.configure(player: player, downloads: DownloadStore(), preferences: preferences)
        handover.configure(
            client: TestFixtures.offlineClient(),
            user: SessionStore.StoredUser(
                id: "user-id",
                name: "Tester",
                serverURL: URL(string: "http://127.0.0.1:9")!,
                serverName: nil,
                serverId: "server-id"
            ),
            deviceInfo: TestFixtures.deviceInfo
        )

        let foreign = PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: "server-id"),
            userFingerprint: HandoverIdentity.userFingerprint(userId: "another-user"),
            instance: "their-device"
        )
        let moved = await handover.continueHandoff(foreign)
        XCTAssertFalse(moved)
        XCTAssertTrue(player.queue.isEmpty)
    }

    /// The cold-launch case: the handoff icon is tapped and the activity
    /// arrives while the session restore is still running. The payload waits
    /// for the sign-in wiring rather than being dropped with nothing wired.
    func testHandoffReceivedWhileSignedOutWaitsForTheWiring() throws {
        let player = PlayerController()
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())

        let payload = PlaybackHandoff.HandoverPayload(serverFingerprint: "fps-123", userFingerprint: "fpu-123", instance: "instance-abc")
        handover.receiveHandoff(payload)

        XCTAssertTrue(handover.isAwaitingHandoff)
        XCTAssertTrue(player.queue.isEmpty)
    }

    /// A wait that outlives its welcome: sign-in long after the tap is its
    /// own story, so the stale payload is dropped, not adopted.
    func testStaleHandoffIsDroppedRatherThanAdoptedLate() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        let user = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "http://127.0.0.1:9")!,
            serverName: nil,
            serverId: "server-id"
        )
        let payload = PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: user.serverId),
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            instance: "source-1"
        )

        // Received with a window that closes before the wiring lands.
        handover.receiveHandoff(payload, window: 0.3)
        XCTAssertTrue(handover.isAwaitingHandoff, "It waits for the wiring like any other")
        try await Task.sleep(for: .milliseconds(450))

        handover.publish(discovered: [TestFixtures.handoverDevice(id: "source-1")])
        handover.configure(client: TestFixtures.stubbedClient(), user: user, deviceInfo: TestFixtures.deviceInfo)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(handover.isAwaitingHandoff, "The stale payload was dropped, not attempted")
        XCTAssertTrue(player.queue.isEmpty)
    }

    /// The whole continuation path: a tap arriving before sign-in waits for
    /// the wiring, then the service finds the source on the LAN and adopts
    /// its live session from `POST /takeover`. The source here is a loopback
    /// stand-in answering with a queue; the destination adopts it.
    func testContinuationAdoptsTheLiveSessionOnceWired() async throws {
        // The source's stand-in: answers POST /takeover with a live listen.
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a", "b"], currentIndex: 1, currentTime: 42, isPlaying: true)
        let source = HandoverHTTPServer { request in
            guard request.method == "POST", request.path == "/takeover",
                  let data = try? JSONEncoder().encode(snapshot)
            else { return .notFound }
            return .json(data)
        }
        let port = try await source.start()
        defer { source.stop() }

        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        let user = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "https://example.com/jellyfin")!,
            serverName: nil,
            serverId: "server-id"
        )

        // The tap lands first, the session restore after.
        let payload = PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: user.serverId),
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            instance: "source-1"
        )
        handover.receiveHandoff(payload)
        XCTAssertTrue(handover.isAwaitingHandoff)

        // The wiring lands — the attempt queues behind it — and the browse
        // reports the source before the attempt's first poll of the list.
        handover.configure(client: TestFixtures.stubbedClient(), user: user, deviceInfo: TestFixtures.deviceInfo)
        handover.publish(discovered: [HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )])

        let landed = await awaitEventually(timeout: 10) {
            player.queue.compactMap(\.item.id) == ["a", "b"] && player.isPlaying
        }
        XCTAssertTrue(landed, "The continuation must adopt the live session")
        XCTAssertFalse(handover.isAwaitingHandoff)
        XCTAssertEqual(player.currentIndex, 1)

        handover.isForeground = false
        handover.endMonitoring()
        player.clearQueue()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// A continuation whose listen can't land here — none of its tracks
    /// resolve against this device's server — fails and leaves this device
    /// as it was, and puts the source back to playing: it paused to hand
    /// over, and nothing took its place.
    func testAContinuationThatCannotLandPutsTheSourceBack() async throws {
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a", "b"], isPlaying: true)
        let commands = ControlRecorder()
        let source = HandoverHTTPServer { request in
            switch (request.method, request.path) {
            case ("POST", "/takeover"):
                guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
                return .json(data)
            case ("POST", "/control"):
                if let command = try? JSONDecoder().decode(HandoverControl.self, from: request.body) {
                    await commands.record(command)
                }
                return HandoverHTTPServer.Response(status: 204, body: Data())
            default:
                return .notFound
            }
        }
        let port = try await source.start()
        defer { source.stop() }
        // This device's server knows none of the source's tracks.
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        let user = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "https://example.com/jellyfin")!,
            serverName: nil,
            serverId: "server-id"
        )
        handover.configure(client: TestFixtures.stubbedClient(), user: user, deviceInfo: TestFixtures.deviceInfo)
        handover.publish(discovered: [HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )])

        let moved = await handover.continueHandoff(PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: user.serverId),
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            instance: "source-1"
        ))

        XCTAssertFalse(moved, "Nothing landed, so the continuation failed")
        XCTAssertTrue(player.queue.isEmpty)
        let actions = await commands.commands.map(\.action)
        XCTAssertEqual(actions, [.play], "The source paused to hand over; it must play again")

        handover.isForeground = false
        try await Task.sleep(for: .milliseconds(200))
    }
}
#endif
