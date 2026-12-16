import SwiftUI

#if os(iOS)
extension View {
    /// Attaches the mini player to the tab bar as a bottom accessory, floating
    /// it above the tab bar and letting it collapse alongside the bar as the
    /// user scrolls.
    func nowPlayingTabAccessory() -> some View {
        modifier(NowPlayingTabAccessoryModifier())
    }
}

/// Installs the mini player as a permanent tab bar accessory. It used to be
/// gated on something playing; with handover, the bar is the standing entry
/// to the player — and through it to other devices' sessions — whatever the
/// local player's state.
///
/// The accessory is still applied to the whole tab view rather than hosted
/// inside a tab: an `if` around the modifier re-creates the tab view when it
/// flips, which throws away every tab's `@State` — including its navigation
/// stack. A condition-free application sidesteps that entirely.
private struct NowPlayingTabAccessoryModifier: ViewModifier {
    @Environment(SessionStore.self) private var session

    func body(content: Content) -> some View {
        content
            .tabViewBottomAccessory(isEnabled: !session.isBrowseOnly) {
                NowPlayingTabAccessory()
            }
            .tabBarMinimizeBehavior(.onScrollDown)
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
