#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import JellyJams

@MainActor
final class NowPlayingDockTests: XCTestCase {
    /// A regular-width phone still has a bottom tab bar in portrait. Exercise
    /// that combination even on simulators with a compact display.
    func testRegularWidthMiniPlayerPlacement() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabs = TabView {
            Tab("Home", systemImage: "house") { Color.clear }
            Tab("Albums", systemImage: "record.circle") { Color.clear }
        }
        .tabViewStyle(.sidebarAdaptable)
        .nowPlayingDock()
        .environment(SessionStore())
        .environment(PlaybackRouter(player: PlayerController()))
        .environment(PlayerPresentation())
        .environment(DownloadStore(directory: directory, session: .shared))
        .environment(\.playbackInspectorPresented, .constant(false))

        let host = UIHostingController(rootView: tabs)
        host.traitOverrides.horizontalSizeClass = .regular
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let controller = try XCTUnwrap(host.children.compactMap { $0 as? UITabBarController }.first)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertNil(controller.bottomAccessory, "The iPad mini player must stay clear of the inspector")
            return
        }
        let accessory = try XCTUnwrap(
            controller.bottomAccessory?.contentView,
            "iPhone must reserve space for Now Playing alongside its tabs"
        )
        let tabsFrame = controller.tabBar.convert(controller.tabBar.bounds, to: window)
        let playerFrame = accessory.convert(accessory.bounds, to: window)
        XCTAssertFalse(playerFrame.isEmpty)
        XCTAssertFalse(playerFrame.intersects(tabsFrame), "Now Playing \(playerFrame) overlaps the tabs \(tabsFrame)")
    }
}
#endif
