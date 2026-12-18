#if !os(tvOS)
import SwiftUI
import XCTest
@testable import JellyJams

@MainActor
final class PlaybackInspectorTests: XCTestCase {
    /// Empty panels must fill the column for their status messages, without
    /// imposing the standalone sheets' 360 by 420 point minimum.
    func testBothPanelsFillTheNarrowestColumnInAShortWindow() {
        let router = PlaybackRouter(player: PlayerController())
        let session = SessionStore()
        let column = CGSize(width: 280, height: 300)

        for panel in [PlaybackPanel.queue, .lyrics] {
            let inspector = PlaybackInspector(selection: .constant(panel))
                .environment(\.playbackInspectorPresented, .constant(true))
                .environment(router)
                .environment(session)
                // The queue accepts dropped and pasted library items, which
                // resolves through the same stores the app root provides.
                .environment(DownloadStore())
                .environment(PlaylistStore())
            #if os(macOS)
            let host = NSHostingController(rootView: inspector)
            #else
            let host = UIHostingController(rootView: inspector)
            #endif

            let size = host.sizeThatFits(in: column)
            XCTAssertEqual(size.width, column.width, accuracy: 1, "\(panel)")
            XCTAssertEqual(size.height, column.height, accuracy: 1, "\(panel)")
        }
    }
}
#endif
