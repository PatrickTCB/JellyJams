import SwiftUI

#if os(iOS)
import UIKit

extension View {
    /// Installs one mini player shared by all the tabs.
    func nowPlayingDock() -> some View {
        modifier(NowPlayingDock())
    }
}

/// The mini player is available even when idle so the listener can reach
/// handover. Changing playback or account permissions must keep each tab's
/// navigation stack intact.
private struct NowPlayingDock: ViewModifier {
    @Environment(SessionStore.self) private var session
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// At regular width the player is pushed onto the tab's navigation stack
    /// rather than presented as a sheet, so the mini player hides while it's
    /// up — it would otherwise float above the pushed player. At compact
    /// width the player is a sheet that already covers the mini player.
    private var hidesForPushedPlayer: Bool {
        horizontalSizeClass == .regular && playerPresentation.isShowingPlayer
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        // An unfolded iPhone Duo has regular width and still puts its tabs
        // at the bottom in portrait. Let the tab bar position its accessory.
        if UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact {
            content
                .tabViewBottomAccessory(isEnabled: !session.isBrowseOnly && !hidesForPushedPlayer) {
                    NowPlayingTabAccessory()
                }
                .tabBarMinimizeBehavior(.onScrollDown)
        } else if !session.isBrowseOnly && !hidesForPushedPlayer {
            // The tab bar accessory extends underneath an iPad inspector.
            // A safe area bar keeps the controls within the browsing column.
            content.safeAreaBar(edge: .bottom, spacing: 0) {
                NowPlayingBar(presentation: .accessory)
                    .glassEffect()
                    .padding(.horizontal)
            }
        } else {
            content
        }
    }
}

/// The mini player as an iOS 26 tab bar accessory, condensed when the tab bar
/// minimises on scroll.
struct NowPlayingTabAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        NowPlayingBar(presentation: placement == .inline ? .accessoryInline : .accessory)
    }
}
#endif
