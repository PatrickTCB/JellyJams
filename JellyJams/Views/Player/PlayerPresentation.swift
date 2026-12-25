import SwiftUI

/// Marker pushed onto a tab's navigation path to show the player as a normal
/// pushed view rather than a sheet. Used on macOS and iOS at regular width,
/// where the inspector can then overlay the player from the shell level.
struct PlayerRoute: Hashable {}

/// Whether the full-screen player is showing.
///
/// This lives outside the view tree because ``NowPlayingBar`` is hosted by the
/// iOS 26 tab bar accessory, which the system tears down and re-creates when a
/// sheet covers the tab bar. State owned by the bar itself is lost when that
/// happens, so a sheet bound to it dismisses as soon as it finishes presenting.
/// Holding the flag here — and binding the sheet to a stable host such as
/// ``MainShellView`` — keeps the player up.
@MainActor
@Observable
final class PlayerPresentation {
    var isShowingPlayer = false
}

/// A sheet or full-screen player can cover the root alert presenter. Only
/// the frontmost playback surface should present a failure.
private struct PlaybackProblemAlert: ViewModifier {
    @Environment(PlayerController.self) private var player
    let isActive: Bool

    func body(content: Content) -> some View {
        content.alert(
            "Playback Problem",
            isPresented: Binding(
                get: { isActive && player.errorMessage != nil },
                set: { if !$0 && isActive { player.dismissError() } }
            )
        ) {
            if player.canRetryPlayback { Button("Retry") { player.retry() } }
            if player.canGoNext { Button("Skip") { player.next() } }
            Button("OK", role: .cancel) { player.dismissError() }
        } message: {
            Text(player.errorMessage ?? "")
        }
    }
}

extension View {
    func playbackProblemAlert(isActive: Bool = true) -> some View {
        modifier(PlaybackProblemAlert(isActive: isActive))
    }
}
