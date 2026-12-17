import Network
import XCTest
@testable import JellyJams

/// The signed-in launch path the unit-test host never reaches: wiring a
/// real client, foregrounding and requesting browsing (which starts the
/// Bonjour browse), and starting playback (which starts the advertisement
/// and API server). Exercises the actual radios on the simulator's network
/// stack.
@MainActor
final class HandoverLaunchTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    /// Names of the `UserDefaults` suites the open-flag tests create,
    /// removed on the way out so a flipped preference never leaks onward.
    private var defaultsSuites: [String] = []

    override func tearDown() {
        HandoverKeys.configured = nil
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites = []
        super.tearDown()
    }

    /// A preferences store on its own suite, with the open flag already set.
    private func makePreferences(open: Bool) -> PreferencesStore {
        let suite = "HandoverLaunchTests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let store = PreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        store.allowsNetworkControl = open
        return store
    }

    func testSignedInWiringStartsBrowseAndAdvertise() async throws {
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        player.configure(client: TestFixtures.offlineClient())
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

        handover.isForeground = true
        // Browsing only opens once the user has asked, via the handover menu.
        handover.requestBrowsing()
        player.play([TestFixtures.item(id: "a")])
        try await Task.sleep(for: .seconds(4))

        handover.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// The advertisement must come back after the listener dies while the
    /// app is away. iOS fails (or silently unregisters) a suspended app's
    /// `NWListener`; the service used to keep the dead wrapper forever —
    /// refreshing a nil listener's service is a no-op — so the device
    /// vanished from every peer's browse until a force quit. Returning to
    /// the foreground must re-advertise, with no player state change to
    /// trigger it: the user paused, left, and came back.
    func testAdvertisingRecoversAfterTheListenerDies() async throws {
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        player.configure(client: TestFixtures.offlineClient())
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
        player.play([TestFixtures.item(id: "a")])
        let started = await awaitEventually { handover.server?.port != nil }
        XCTAssertTrue(started, "The advertisement must come up with a local listen")
        let dead = try XCTUnwrap(handover.server)

        // The listener dies the way the `.failed` path leaves it: stopped,
        // wrapper kept.
        dead.stop()
        let died = await awaitEventually { !dead.isAlive }
        XCTAssertTrue(died)

        // The user returns to the app; nothing about the player changed.
        handover.isForeground = false
        handover.isForeground = true

        let recovered = await awaitEventually {
            guard let server = handover.server, server !== dead, let port = server.port else { return false }
            // Any answered request proves the listener is live. Without an
            // Authorization header the server answers 401 before touching the
            // auth probe — so this measures the listener, not the (offline)
            // verifying server.
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/session")!)
            request.timeoutInterval = 2
            guard let (_, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else { return false }
            return http.statusCode > 0
        }
        XCTAssertTrue(recovered, "Returning to the foreground must re-advertise after the listener died")

        handover.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// The advertisement carries the listen's identity in its TXT, so a
    /// controller can remember "session x on device y" and resume following
    /// after a relaunch. A second service in the same process — a different
    /// install id — browses the first one's advertisement over the real
    /// radios and reads the id back.
    func testAdvertisementCarriesTheListenId() async throws {
        let user = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "http://127.0.0.1:9")!,
            serverName: nil,
            serverId: "server-id"
        )
        let player = PlayerController()
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        player.configure(client: TestFixtures.offlineClient())
        handover.configure(client: TestFixtures.offlineClient(), user: user, deviceInfo: TestFixtures.deviceInfo)
        player.play([TestFixtures.item(id: "a")])

        let observerPlayer = PlayerController()
        let observer = HandoverService(router: PlaybackRouter(player: observerPlayer))
        observer.configure(player: observerPlayer, downloads: DownloadStore(), preferences: PreferencesStore())
        var observerInfo = TestFixtures.deviceInfo
        observerInfo.deviceId = "observer-device"
        observer.configure(client: TestFixtures.offlineClient(), user: user, deviceInfo: observerInfo)
        observer.isForeground = true
        observer.requestBrowsing()

        let found = await awaitEventually(timeout: 10) {
            observer.discoveredDevices.contains {
                $0.id == TestFixtures.deviceInfo.deviceId && $0.sessionId == player.listenId.uuidString
            }
        }
        XCTAssertTrue(found, "The browse must read the listen id from the advertisement's TXT")

        handover.isForeground = false
        observer.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        observer.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// Two devices signed into the same user and server id must discover each
    /// other even when they connect over different addresses — e.g. a laptop
    /// on `localhost` and a phone on `laptop.local`.
    func testPeersWithDifferentServerAddressesMatchByServerId() async throws {
        let localhostUser = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "http://localhost:8096")!,
            serverName: nil,
            serverId: "same-server-id"
        )
        let lanUser = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "http://laptop.local:8096")!,
            serverName: nil,
            serverId: "same-server-id"
        )
        let player = PlayerController()
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        player.configure(client: TestFixtures.offlineClient())
        handover.configure(client: TestFixtures.offlineClient(), user: localhostUser, deviceInfo: TestFixtures.deviceInfo)
        player.play([TestFixtures.item(id: "a")])

        let observerPlayer = PlayerController()
        let observer = HandoverService(router: PlaybackRouter(player: observerPlayer))
        observer.configure(player: observerPlayer, downloads: DownloadStore(), preferences: PreferencesStore())
        var observerInfo = TestFixtures.deviceInfo
        observerInfo.deviceId = "observer-device"
        observer.configure(client: TestFixtures.offlineClient(), user: lanUser, deviceInfo: observerInfo)
        observer.isForeground = true
        observer.requestBrowsing()

        let found = await awaitEventually(timeout: 10) {
            observer.discoveredDevices.contains { $0.id == TestFixtures.deviceInfo.deviceId }
        }
        XCTAssertTrue(found, "Peers sharing a server id must discover each other regardless of host address")

        handover.isForeground = false
        observer.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        observer.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }

    // MARK: - Open network control

    private func user(id: String, serverId: String = "server-id") -> SessionStore.StoredUser {
        SessionStore.StoredUser(
            id: id,
            name: "Tester",
            serverURL: URL(string: "http://127.0.0.1:9")!,
            serverName: nil,
            serverId: serverId
        )
    }

    /// A source playing locally and an observer browsing for it: two installs
    /// in one process, signed in as the given accounts, the source's open flag
    /// already set. The preferences store comes back so a test can flip the
    /// flag while the advertisement is live.
    private func makeSourceAndObserver(
        sourceUser: SessionStore.StoredUser,
        observerUser: SessionStore.StoredUser,
        sourceOpen: Bool
    ) -> (PlayerController, HandoverService, HandoverService, PreferencesStore) {
        let preferences = makePreferences(open: sourceOpen)
        let player = PlayerController()
        let handover = HandoverService(router: PlaybackRouter(player: player))
        handover.configure(player: player, downloads: DownloadStore(), preferences: preferences)
        player.configure(client: TestFixtures.offlineClient())
        handover.configure(client: TestFixtures.offlineClient(), user: sourceUser, deviceInfo: TestFixtures.deviceInfo)
        player.play([TestFixtures.item(id: "a")])

        let observerPlayer = PlayerController()
        let observer = HandoverService(router: PlaybackRouter(player: observerPlayer))
        observer.configure(player: observerPlayer, downloads: DownloadStore(), preferences: makePreferences(open: false))
        var observerInfo = TestFixtures.deviceInfo
        observerInfo.deviceId = "observer-device"
        observer.configure(client: TestFixtures.offlineClient(), user: observerUser, deviceInfo: observerInfo)
        observer.isForeground = true
        observer.requestBrowsing()
        return (player, handover, observer, preferences)
    }

    private func standDown(_ player: PlayerController, _ handover: HandoverService, _ observer: HandoverService) async {
        handover.isForeground = false
        observer.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        observer.endMonitoring()
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// The feature's discovery half: a device that has opened control to the
    /// network is visible to every user on the same server — and carries the
    /// source account's `fpu`, so the controller knows the session is not its
    /// own to hand over.
    func testOpenDeviceIsDiscoveredByAnotherUser() async throws {
        let (player, handover, observer, preferences) = makeSourceAndObserver(
            sourceUser: user(id: "user-id"),
            observerUser: user(id: "other-user"),
            sourceOpen: true
        )
        // The service holds its preferences weakly: the flag must stay alive
        // for the whole test, or the TXT falls back to closed.
        defer { withExtendedLifetime(preferences) {} }

        let found = await awaitEventually(timeout: 10) {
            observer.discoveredDevices.contains { $0.id == TestFixtures.deviceInfo.deviceId }
        }
        XCTAssertTrue(found, "An open device must be visible to every user on the same server")
        let device = observer.discoveredDevices.first { $0.id == TestFixtures.deviceInfo.deviceId }
        XCTAssertEqual(device?.userFingerprint, HandoverIdentity.userFingerprint(userId: "user-id"))

        await standDown(player, handover, observer)
    }

    /// A closed device belongs to its own account only — and flipping the
    /// flag refreshes the live advertisement, no restart needed.
    func testClosedDeviceIsInvisibleToAnotherUserUntilOpened() async throws {
        let (player, handover, observer, preferences) = makeSourceAndObserver(
            sourceUser: user(id: "user-id"),
            observerUser: user(id: "other-user"),
            sourceOpen: false
        )

        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(
            observer.discoveredDevices.contains { $0.id == TestFixtures.deviceInfo.deviceId },
            "A closed device must not surface for another account"
        )

        preferences.allowsNetworkControl = true
        let found = await awaitEventually(timeout: 10) {
            observer.discoveredDevices.contains { $0.id == TestFixtures.deviceInfo.deviceId }
        }
        XCTAssertTrue(found, "Flipping the flag must update the TXT without dropping the listener")

        await standDown(player, handover, observer)
    }

    /// Open control never crosses servers: the `fps` scope holds even when
    /// the source has opened itself to everyone.
    func testOpenDeviceIsInvisibleToAnotherServer() async throws {
        let (player, handover, observer, preferences) = makeSourceAndObserver(
            sourceUser: user(id: "user-id"),
            observerUser: user(id: "user-id", serverId: "other-server"),
            sourceOpen: true
        )
        defer { withExtendedLifetime(preferences) {} }

        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(
            observer.discoveredDevices.contains { $0.id == TestFixtures.deviceInfo.deviceId },
            "An open device is still only for its own server's users"
        )

        await standDown(player, handover, observer)
    }
}
