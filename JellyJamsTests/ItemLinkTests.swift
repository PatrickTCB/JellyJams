import XCTest
@testable import JellyJams

/// The link grammar: `jellyjams://<serverId>/<itemId>?startplayback=true`.
/// Parsing is strict about shape and lenient about spelling — see
/// ``ItemLink``.
final class ItemLinkTests: XCTestCase {
    func testParsesServerAndItemWithoutAFlag() throws {
        let link = try XCTUnwrap(ItemLink(url: XCTUnwrap(URL(string: "jellyjams://server-id/item-id"))))

        XCTAssertEqual(link.serverId, "server-id")
        XCTAssertEqual(link.itemId, "item-id")
        XCTAssertFalse(link.startPlayback, "No flag means open, not play")
    }

    func testStartPlaybackFlagIsABoolean() throws {
        func link(_ query: String) throws -> ItemLink {
            try XCTUnwrap(ItemLink(url: XCTUnwrap(URL(string: "jellyjams://server-id/item-id?\(query)"))))
        }

        XCTAssertTrue(try link("startplayback=true").startPlayback)
        XCTAssertFalse(try link("startplayback=false").startPlayback)
        XCTAssertFalse(try link("startplayback").startPlayback, "A bare flag is not a request to play")
        XCTAssertFalse(try link("startplayback=yes").startPlayback, "Only the literal true plays")
    }

    func testSchemeAndFlagAreCaseInsensitive() throws {
        let link = try XCTUnwrap(ItemLink(url: XCTUnwrap(URL(string: "JELLYJAMS://server-id/item-id?StartPlayback=TRUE"))))

        XCTAssertEqual(link.serverId, "server-id")
        XCTAssertEqual(link.itemId, "item-id")
        XCTAssertTrue(link.startPlayback)
    }

    func testUnknownQueryItemsAreIgnored() throws {
        let link = try XCTUnwrap(ItemLink(url: XCTUnwrap(URL(string: "jellyjams://server-id/item-id?utm_source=share&startplayback=true&other=1"))))

        XCTAssertTrue(link.startPlayback)
    }

    func testTrailingSlashIsTolerated() throws {
        let link = try XCTUnwrap(ItemLink(url: XCTUnwrap(URL(string: "jellyjams://server-id/item-id/"))))

        XCTAssertEqual(link.itemId, "item-id")
    }

    func testRejectsMalformedLinks() {
        for address in [
            "https://server-id/item-id",          // not the app's scheme
            "jellyjams:///item-id",               // no server
            "jellyjams://server-id",              // no item
            "jellyjams://server-id/",             // empty item
            "jellyjams://server-id/item/extra",   // more than one component
        ] {
            XCTAssertNil(ItemLink(url: URL(string: address)!), address)
        }
    }

    // MARK: - Building

    func testBuiltURLShape() throws {
        let open = try XCTUnwrap(ItemLink(serverId: "server-id", itemId: "item-id").url)
        XCTAssertEqual(open.absoluteString, "jellyjams://server-id/item-id")

        let play = try XCTUnwrap(ItemLink(serverId: "server-id", itemId: "item-id", startPlayback: true).url)
        XCTAssertEqual(play.absoluteString, "jellyjams://server-id/item-id?startplayback=true")
    }

    func testBuiltURLsRoundTripThroughTheParser() throws {
        for startPlayback in [false, true] {
            let link = ItemLink(serverId: "server-id", itemId: "item-id", startPlayback: startPlayback)
            let parsed = try XCTUnwrap(ItemLink(url: XCTUnwrap(link.url)))
            XCTAssertEqual(parsed, link)
        }
    }
}
