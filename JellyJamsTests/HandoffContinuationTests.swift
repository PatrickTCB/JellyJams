#if !os(tvOS)
import XCTest
@testable import JellyJams

/// The Handoff activity's handover payload: it rides alongside the anchored
/// item, parses back cleanly, and is absent for activities that predate it.
@MainActor
final class HandoffContinuationTests: XCTestCase {
    private func makeActivity() -> NSUserActivity {
        NSUserActivity(activityType: PlaybackHandoff.activityType)
    }

    func testPayloadRoundTripsAlongsideTheAnchor() {
        let activity = makeActivity()
        let target = TestFixtures.item(id: "album-1", type: .musicAlbum)
        let payload = PlaybackHandoff.HandoverPayload(fingerprint: "fp-123", instance: "instance-abc")

        PlaybackHandoff.configure(activity, target: target, handover: payload)

        XCTAssertEqual(PlaybackHandoff.handoverPayload(from: activity), payload)
        // The anchored item still resolves the old way.
        XCTAssertEqual(PlaybackHandoff.target(from: activity)?.id, "album-1")
    }

    func testNoPayloadWhenNotProvided() {
        let activity = makeActivity()
        PlaybackHandoff.configure(activity, target: TestFixtures.item(id: "album-1", type: .musicAlbum))
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
    }

    func testPayloadWithoutAnchor() {
        let activity = makeActivity()
        let payload = PlaybackHandoff.HandoverPayload(fingerprint: "fp", instance: "inst")
        PlaybackHandoff.configure(activity, target: nil, handover: payload)
        XCTAssertEqual(PlaybackHandoff.handoverPayload(from: activity), payload)
        XCTAssertNil(PlaybackHandoff.target(from: activity))
    }

    func testMalformedPayloadIsNil() {
        let activity = makeActivity()
        activity.userInfo = ["handoverFingerprint": "fp"]  // missing instance
        XCTAssertNil(PlaybackHandoff.handoverPayload(from: activity))
        activity.userInfo = ["handoverFingerprint": "", "handoverInstance": "inst"]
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
                serverName: nil
            ),
            deviceInfo: TestFixtures.deviceInfo
        )

        let foreign = PlaybackHandoff.HandoverPayload(fingerprint: "someone-elses-fingerprint", instance: "their-device")
        let moved = await handover.continueHandoff(foreign)
        XCTAssertFalse(moved)
        XCTAssertTrue(player.queue.isEmpty)
    }
}
#endif
