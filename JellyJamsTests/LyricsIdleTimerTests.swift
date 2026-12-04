#if os(tvOS)
import SwiftUI
import UIKit
import XCTest
@testable import JellyJams

/// The lyrics sheet's side of the screen saver contract: while the lines
/// are on screen the idle timer is held off — they are read from across the
/// room with the remote put down — and handed back when the sheet goes
/// away, so the listener's own "Start After" setting owns the screen
/// everywhere else.
///
/// The sheet is presented and dismissed the way the app presents it, so
/// appear and disappear arrive through the same presentation lifecycle.
/// The screen saver itself never runs in the simulator; the idle timer flag
/// is the app's whole side of the contract, so that is what is asserted.
/// The player's own opt-out of sleep prevention (see ``PlayerController``)
/// is a one-time property set on a private `AVPlayer`, verified on device.
@MainActor
final class LyricsIdleTimerTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func testLyricsHoldTheIdleTimerWhileShownAndHandItBackOnDismiss() async throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first,
            "The test host has no window scene"
        )
        let presentation = Presentation()
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: LyricsHost(presentation: presentation, player: player, router: router)
        )
        window.makeKeyAndVisible()
        self.window = window

        try await waitForIdleTimerDisabled(true)

        presentation.isShowing = false

        try await waitForIdleTimerDisabled(false)
    }

    /// SwiftUI delivers appear and disappear on its own schedule; poll the
    /// flag the way the row tests poll for layout, then assert it landed.
    private func waitForIdleTimerDisabled(_ expected: Bool) async throws {
        let deadline = Date.now + 5
        while UIApplication.shared.isIdleTimerDisabled != expected, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(UIApplication.shared.isIdleTimerDisabled, expected)
    }
}

/// The sheet's presentation state, flipped by the test the way the player
/// and the song rows flip their own flags.
@Observable
private final class Presentation {
    var isShowing = true
}

/// Hosts the lyrics sheet over an empty screen. No track and nothing
/// playing: the sheet shows its "No Lyrics" state without touching the
/// network, and still wears the idle-timer modifier.
private struct LyricsHost: View {
    let presentation: Presentation
    let player: PlayerController
    let router: PlaybackRouter

    var body: some View {
        Color.clear
            .sheet(isPresented: Bindable(presentation).isShowing) {
                LyricsView()
                    .environment(SessionStore())
                    .environment(player)
                    .environment(router)
            }
    }
}
#endif
