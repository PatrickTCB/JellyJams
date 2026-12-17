import Network
import XCTest
@testable import JellyJams

/// Remembering the followed session and resuming it at launch: the pick is
/// persisted (account, device, listen), survives backgrounding and force
/// quits, and the next launch follows it again only while the same listen is
/// still going. The listen id is the source's `listenId` as its TXT
/// publishes it — stable across the source's track advances, so the resume
/// lands on the same listen even an hour and twenty tracks later.
@MainActor
final class HandoverResumeTests: XCTestCase {
    private let suiteName = "HandoverResumeTests.\(UUID().uuidString)"
    private var defaults: UserDefaults!
    private let user = SessionStore.StoredUser(
        id: "user-id",
        name: "Tester",
        serverURL: URL(string: "http://127.0.0.1:9")!,
        serverName: nil,
        serverId: "server-id"
    )
    private var serverFingerprint: String {
        HandoverIdentity.serverFingerprint(serverId: user.serverId)
    }
    private var userFingerprint: String {
        HandoverIdentity.userFingerprint(userId: user.id)
    }

    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        HandoverKeys.configured = nil
        URLProtocolStub.handler = nil
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeHandover(
        player: PlayerController,
        router: PlaybackRouter,
        client: JellyfinService = TestFixtures.offlineClient(),
        resumeWindow: TimeInterval = 30
    ) -> HandoverService {
        let handover = HandoverService(router: router, defaults: defaults, resumeWindow: resumeWindow)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        handover.configure(client: client, user: user, deviceInfo: TestFixtures.deviceInfo)
        return handover
    }

    /// A launched service with memory already on disk: the relaunch half of
    /// a remember-then-resume pair.
    private func makeRelaunchedHandover(resumeWindow: TimeInterval = 30) -> (PlayerController, PlaybackRouter, HandoverService) {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router, resumeWindow: resumeWindow)
        return (player, router, handover)
    }

    private func rememberASelectedSession(sessionId: String = "listen-1") {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: sessionId)
        handover.publish(discovered: [device])
        handover.select(device)
        handover.endMonitoring()
    }

    // MARK: - Remembering

    func testSelectingRemembersTheDeviceAndListen() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)

        let expected = RememberedMonitor(
            serverFingerprint: serverFingerprint,
            userFingerprint: userFingerprint,
            instanceId: "source-1",
            listenId: "listen-1"
        )
        XCTAssertEqual(handover.rememberedMonitor, expected)
        let data = try XCTUnwrap(defaults.data(forKey: "jellyjams.handoverMonitor"))
        XCTAssertEqual(try JSONDecoder().decode(RememberedMonitor.self, from: data), expected)

        handover.endMonitoring()
    }

    /// An older build advertises no listen id: there is nothing a resume
    /// could match against, so the pick leaves no memory.
    func testSelectingADeviceWithoutASessionRemembersNothing() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1")

        handover.publish(discovered: [device])
        handover.select(device)

        XCTAssertNotNil(handover.monitor)
        XCTAssertNil(handover.rememberedMonitor)
        XCTAssertNil(defaults.object(forKey: "jellyjams.handoverMonitor"))

        handover.endMonitoring()
    }

    func testReturningToLocalForgetsTheSession() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        handover.returnToLocal()

        XCTAssertNil(handover.rememberedMonitor)
        XCTAssertNil(defaults.object(forKey: "jellyjams.handoverMonitor"))
    }

    func testLosingTheDeviceForgetsTheSession() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        handover.monitorLost(device.id)

        XCTAssertNil(handover.monitor)
        XCTAssertNil(handover.rememberedMonitor, "A resume must not chase a device that is gone")
    }

    /// A local listen (Siri) takes precedence — and supersedes the memory:
    /// the listen is here now, not on the device being followed.
    func testALocalListenForgetsTheSession() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        player.play([TestFixtures.item(id: "a")])
        handover.publish(discovered: [device])

        XCTAssertNil(handover.monitor)
        XCTAssertNil(handover.rememberedMonitor)
    }

    /// Backgrounding stands the radios down and ends the monitor — but the
    /// memory is exactly what must survive it: the app may be killed away,
    /// and the next launch resumes from what was persisted.
    func testBackgroundingEndsTheMonitorButKeepsTheMemory() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        handover.isForeground = false

        XCTAssertNil(handover.monitor, "The browse stands down, and the monitor with it")
        XCTAssertNotNil(handover.rememberedMonitor, "The memory outlives the process's radios")
        XCTAssertNotNil(defaults.object(forKey: "jellyjams.handoverMonitor"))
    }

    func testSigningOutForgetsTheSession() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        handover.configure(client: nil, user: nil, deviceInfo: TestFixtures.deviceInfo)

        XCTAssertNil(handover.rememberedMonitor)
        XCTAssertNil(defaults.object(forKey: "jellyjams.handoverMonitor"))
    }

    /// The source starts a new listen while being followed: the memory must
    /// name the listen actually being followed, not the one the pick landed
    /// on, or the next launch would chase a session that is over.
    func testTheMemoryFollowsTheSourcesNewListen() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))

        handover.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])
        handover.select(TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1"))
        handover.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-2")])

        XCTAssertEqual(handover.rememberedMonitor?.listenId, "listen-2")
        XCTAssertNotNil(handover.monitor, "Following continues across the source's new listen")

        handover.endMonitoring()
    }

    // MARK: - Resume (launch and foreground)

    func testLaunchResumesTheRememberedListen() {
        rememberASelectedSession()

        let (_, router, relaunched) = makeRelaunchedHandover()
        XCTAssertTrue(relaunched.isBrowsingRequested, "The resume asks for the browse itself")
        XCTAssertNil(relaunched.monitor, "Nothing is followed until the browse answers")

        relaunched.armResume()
        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])

        XCTAssertEqual(relaunched.monitor?.device.id, "source-1")
        XCTAssertTrue(router.surface.isRemote)
        XCTAssertNotNil(relaunched.rememberedMonitor, "The resumed session is remembered in turn")

        relaunched.endMonitoring()
    }

    /// The device is there but playing something else: the remembered
    /// session is over, and the resume gives up at once rather than latching
    /// onto a listen the user never picked.
    func testLaunchResumeIgnoresADifferentListen() {
        rememberASelectedSession()

        let (_, router, relaunched) = makeRelaunchedHandover()
        relaunched.armResume()
        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "a-new-listen")])

        XCTAssertNil(relaunched.monitor)
        XCTAssertFalse(router.surface.isRemote)
        XCTAssertNil(relaunched.rememberedMonitor)
    }

    func testLaunchResumeGivesUpWhenTheDeviceNeverAppears() async {
        rememberASelectedSession()

        let (_, _, relaunched) = makeRelaunchedHandover(resumeWindow: 0.2)
        relaunched.armResume()
        let gaveUp = await awaitEventually(timeout: 3) { relaunched.rememberedMonitor == nil }
        XCTAssertTrue(gaveUp, "The window closes on a device that never showed")

        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])
        XCTAssertNil(relaunched.monitor, "A late browse must not resurrect a given-up resume")
    }

    func testLaunchResumeStandsDownForALocalListen() {
        rememberASelectedSession()

        let (player, _, relaunched) = makeRelaunchedHandover()
        player.play([TestFixtures.item(id: "a")])
        relaunched.armResume()
        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])

        XCTAssertNil(relaunched.monitor, "A local listen takes precedence over a resume")
        XCTAssertNil(relaunched.rememberedMonitor)
    }

    func testAnotherAccountsMemoryIsDroppedAtWiring() throws {
        let record = RememberedMonitor(
            serverFingerprint: serverFingerprint,
            userFingerprint: "another-account",
            instanceId: "source-1",
            listenId: "listen-1"
        )
        defaults.set(try JSONEncoder().encode(record), forKey: "jellyjams.handoverMonitor")

        let (_, _, relaunched) = makeRelaunchedHandover()
        XCTAssertNil(relaunched.rememberedMonitor)

        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])
        XCTAssertNil(relaunched.monitor, "Another account's session is never resumed")
    }

    /// The server half of the memory's scope: a session remembered on
    /// another Jellyfin instance is dropped just like another account's.
    func testAnotherServersMemoryIsDroppedAtWiring() throws {
        let record = RememberedMonitor(
            serverFingerprint: "another-server",
            userFingerprint: userFingerprint,
            instanceId: "source-1",
            listenId: "listen-1"
        )
        defaults.set(try JSONEncoder().encode(record), forKey: "jellyjams.handoverMonitor")

        let (_, _, relaunched) = makeRelaunchedHandover()
        XCTAssertNil(relaunched.rememberedMonitor)

        relaunched.publish(discovered: [TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")])
        XCTAssertNil(relaunched.monitor, "Another server's session is never resumed")
    }

    /// An explicit pick while a resume is still in flight supersedes it:
    /// the browse landing the remembered device afterwards must not replace
    /// what the user just chose.
    func testAnExplicitPickSupersedesAPendingResume() {
        rememberASelectedSession(sessionId: "listen-A")

        let (_, _, relaunched) = makeRelaunchedHandover()
        relaunched.armResume()
        let picked = TestFixtures.handoverDevice(id: "source-2", sessionId: "listen-B")
        relaunched.select(picked)

        relaunched.publish(discovered: [
            TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-A"),
            picked,
        ])

        XCTAssertEqual(relaunched.monitor?.device.id, "source-2", "The pick stands")
        XCTAssertEqual(relaunched.rememberedMonitor?.listenId, "listen-B")

        relaunched.endMonitoring()
    }

    /// The whole point of the foreground resume: controlling a session,
    /// switching away (the radios stand down, the monitor ends, the memory
    /// stays), and switching back picks the same session up again without a
    /// menu trip.
    func testForegroundingResumesAfterBackgrounding() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        XCTAssertNotNil(handover.monitor)

        // Switch away: the monitor ends but the memory is kept.
        handover.isForeground = false
        XCTAssertNil(handover.monitor)
        XCTAssertNotNil(handover.rememberedMonitor)

        // Switch back: the foreground re-arms, and the browse resumes it.
        handover.armResume()
        handover.publish(discovered: [device])
        XCTAssertNotNil(handover.monitor, "Returning to the foreground resumes the session")
        XCTAssertEqual(handover.monitor?.device.id, "source-1")

        handover.endMonitoring()
    }

    /// The guard the user asked for: if the last device this app was
    /// controlling was itself, a foreground must not resume anything.
    /// Returning to local forgets the session, so there is nothing to arm.
    func testForegroundResumeDoesNotFireAfterReturningToLocal() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        handover.returnToLocal()
        XCTAssertNil(handover.rememberedMonitor)

        handover.armResume()
        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor, "The last device was this one — no resume")
        XCTAssertFalse(handover.router.surface.isRemote)
    }

    /// A local listen started while away (Siri) likewise means the last
    /// device was this one: the memory is gone and the foreground stands down.
    func testForegroundResumeDoesNotFireWhenALocalListenStarted() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let handover = makeHandover(player: player, router: PlaybackRouter(player: player))
        let device = TestFixtures.handoverDevice(id: "source-1", sessionId: "listen-1")

        handover.publish(discovered: [device])
        handover.select(device)
        // A local listen takes precedence and forgets the remote session.
        player.play([TestFixtures.item(id: "a")])
        handover.publish(discovered: [device])
        XCTAssertNil(handover.rememberedMonitor)

        handover.armResume()
        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor, "Playing locally means the last device was this one")
    }

    /// "Move playback session here": this device becomes the player, so
    /// there is no remote session left to resume — and the adopted listen
    /// keeps its identity.
    func testTakingOverForgetsTheSession() async throws {
        let listen = UUID()
        let snapshot = TestFixtures.handoverSnapshot(
            queueIDs: ["a", "b"],
            currentIndex: 1,
            currentTime: 42,
            isPlaying: true,
            listenId: listen
        )
        let source = HandoverHTTPServer { request in
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            switch (request.method, request.path) {
            case ("GET", "/session"), ("POST", "/takeover"): return .json(data)
            default: return .notFound
            }
        }
        let port = try await source.start()
        defer { source.stop() }
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio")]))
        }

        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let handover = makeHandover(
            player: player,
            router: PlaybackRouter(player: player),
            client: TestFixtures.stubbedClient()
        )
        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            userFingerprint: userFingerprint,
            sessionId: listen.uuidString,
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        handover.publish(discovered: [device])
        handover.select(device)
        XCTAssertNotNil(handover.rememberedMonitor)

        handover.movePlaybackHere()

        let landed = await awaitEventually(timeout: 10) {
            player.queue.compactMap(\.item.id) == ["a", "b"]
                && handover.monitor == nil
                && handover.rememberedMonitor == nil
        }
        XCTAssertTrue(landed, "The takeover lands locally and forgets the remote session")
        XCTAssertEqual(player.listenId, listen, "The adopted listen keeps its identity")
    }

    /// A move whose listen can't land here — none of its tracks resolve
    /// against this device's server — must leave this device following the
    /// source, memory and all, and put the source back to playing: it paused
    /// to hand over, and nothing took its place.
    func testATakeoverThatCannotLandKeepsFollowingTheSource() async throws {
        let listen = UUID()
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a", "b"], isPlaying: true, listenId: listen)
        let commands = ControlRecorder()
        let source = HandoverHTTPServer { request in
            switch (request.method, request.path) {
            case ("GET", "/session"), ("POST", "/takeover"):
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
        let handover = makeHandover(
            player: player,
            router: PlaybackRouter(player: player),
            client: TestFixtures.stubbedClient()
        )
        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            userFingerprint: userFingerprint,
            sessionId: listen.uuidString,
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        handover.publish(discovered: [device])
        handover.select(device)

        handover.movePlaybackHere()

        let resumed = await awaitEventually { await commands.commands.map(\.action).contains(.play) }
        XCTAssertTrue(resumed, "The source paused to hand over; with nothing landed here it must play again")
        XCTAssertNotNil(handover.monitor, "Still following the source")
        XCTAssertNotNil(handover.monitor?.errorMessage, "The move that didn't happen says why")
        XCTAssertNotNil(handover.rememberedMonitor, "The followed session is still the one to resume")
        XCTAssertNil(player.currentItem)

        handover.endMonitoring()
    }

    // MARK: - The listen's identity

    func testListenIdSurvivesTrackAdvancesButNotANewListen() {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())

        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])
        let listen = player.listenId
        player.next()
        XCTAssertEqual(player.listenId, listen, "Advancing the queue is the same listen")

        player.play([TestFixtures.item(id: "c")])
        XCTAssertNotEqual(player.listenId, listen, "A new listen is a new session")
    }

    func testSnapshotCarriesTheListenId() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])

        let snapshot = try XCTUnwrap(player.handoverSnapshot())
        XCTAssertEqual(snapshot.listenId, player.listenId)
    }

    func testTakeoverAdoptsTheSourcesListenId() async {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        let listen = UUID()

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(queueIDs: ["a"], listenId: listen))

        XCTAssertTrue(adopted)
        XCTAssertEqual(player.listenId, listen)
    }

    #if os(iOS)
    /// The persisted resume point carries the listen id, so a source that
    /// relaunches and restores its queue still advertises the session its
    /// controllers remember. A state saved before listens had identities
    /// restores too, with a fresh id.
    func testRestoreKeepsTheListenId() async throws {
        let key = "jellyjams.playbackState"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio")]))
        }

        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "a")])
        let listen = player.listenId
        player.savePlaybackState()

        let restored = PlayerController()
        restored.configure(client: TestFixtures.stubbedClient())
        restored.restorePlaybackState()
        let landed = await awaitEventually { !restored.queue.isEmpty }
        XCTAssertTrue(landed)
        XCTAssertEqual(restored.listenId, listen, "A restored listen keeps its identity")

        // Strip the id the way a pre-listen-id build's saved state lacks it.
        // Re-save from `player` so we modify a clean snapshot of its listen.
        player.savePlaybackState()
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "listenId")
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: json), forKey: key)

        let legacy = PlayerController()
        legacy.configure(client: TestFixtures.stubbedClient())
        legacy.restorePlaybackState()
        let legacyLanded = await awaitEventually { !legacy.queue.isEmpty }
        XCTAssertTrue(legacyLanded, "A legacy state still restores")
        XCTAssertNotEqual(legacy.listenId, listen, "Without a saved id the listen starts a fresh one")
    }
    #endif
}