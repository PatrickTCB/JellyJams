import XCTest
@testable import JellyJams

/// The web client's item link: `<serverURL>/web/index.html#!/details?id=<itemId>&serverId=<serverId>`
/// — see ``JellyfinWebLink``.
final class JellyfinWebLinkTests: XCTestCase {
    func testItemURL() throws {
        let url = try XCTUnwrap(JellyfinWebLink.itemURL(
            serverURL: XCTUnwrap(URL(string: "https://music.example.com")),
            serverId: "server-id",
            itemId: "item-id"
        ))

        XCTAssertEqual(
            url.absoluteString,
            "https://music.example.com/web/index.html#!/details?id=item-id&serverId=server-id"
        )
    }

    func testServerBehindAPathPrefixKeepsIt() throws {
        let url = try XCTUnwrap(JellyfinWebLink.itemURL(
            serverURL: XCTUnwrap(URL(string: "https://example.com/jellyfin")),
            serverId: "server-id",
            itemId: "item-id"
        ))

        XCTAssertEqual(
            url.absoluteString,
            "https://example.com/jellyfin/web/index.html#!/details?id=item-id&serverId=server-id"
        )
    }

    func testRouteAndParametersLiveInTheFragment() throws {
        let url = try XCTUnwrap(JellyfinWebLink.itemURL(
            serverURL: XCTUnwrap(URL(string: "https://music.example.com")),
            serverId: "server-id",
            itemId: "item-id"
        ))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.path, "/web/index.html")
        XCTAssertNil(components.query, "The web app routes client-side; the parameters ride in the fragment")
        XCTAssertEqual(components.fragment, "!/details?id=item-id&serverId=server-id")
    }
}
