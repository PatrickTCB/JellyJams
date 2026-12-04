import XCTest
@testable import JellyJams

/// The signed-in launch path the unit-test host never reaches: wiring a
/// real client, foregrounding (which starts the Bonjour browse), and
/// starting playback (which starts the advertisement and API server).
/// Exercises the actual radios on the simulator's network stack.
@MainActor
final class HandoverLaunchTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    override func tearDown() {
        HandoverKeys.configured = nil
        super.tearDown()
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
                serverName: nil
            ),
            deviceInfo: TestFixtures.deviceInfo
        )

        handover.isForeground = true
        // The UI-readiness gate: browsing only opens once the root view has
        // activated the service and a few seconds of foreground have passed
        // (the launch-screen hang fix).
        handover.activate()
        player.play([TestFixtures.item(id: "a")])
        try await Task.sleep(for: .seconds(4))

        handover.isForeground = false
        player.clearQueue()
        handover.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }
}
