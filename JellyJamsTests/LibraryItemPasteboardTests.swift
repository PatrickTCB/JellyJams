#if os(macOS)
import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import JellyJams

/// The context menu's Copy writes the same representations the system Copy
/// command carries — verified against the real pasteboard, restored after
/// each test so the developer's clipboard survives the suite.
@MainActor
final class LibraryItemPasteboardTests: XCTestCase {
    private var savedItems: [[String: Data]] = []

    override func setUp() {
        super.setUp()
        savedItems = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            var contents: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { contents[type.rawValue] = data }
            }
            return contents
        }
    }

    override func tearDown() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = savedItems.map { contents in
            let item = NSPasteboardItem()
            for (type, data) in contents {
                item.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
        super.tearDown()
    }

    func testCopyWritesTheLibraryItemTypeAndText() throws {
        let artist = BaseItemDto(id: "artist-1", name: "Bad Artist", type: .musicArtist)
        let transfer = try XCTUnwrap(LibraryItemTransfer(item: artist))

        LibraryItemTransfer.copyToPasteboard([transfer])

        let pasteboard = NSPasteboard.general
        let libraryType = NSPasteboard.PasteboardType(UTType.jellyJamsLibraryItem.identifier)
        let data = try XCTUnwrap(pasteboard.data(forType: libraryType), "the in-app type must be on the pasteboard")
        let decoded = try JSONDecoder().decode(LibraryItemTransfer.self, from: data)
        XCTAssertEqual(decoded.item.id, "artist-1")
        XCTAssertEqual(decoded.item.itemType, .musicArtist)
        XCTAssertEqual(pasteboard.string(forType: .string), "Bad Artist")
    }

    func testCopyOfASelectionWritesOnePasteboardItemPerTrack() throws {
        let tracks = [
            BaseItemDto(album: "Bad Songs", artists: ["Bad Artist"], id: "song-1", name: "First", type: .audio),
            BaseItemDto(album: "Bad Songs", artists: ["Bad Artist"], id: "song-2", name: "Second", type: .audio),
        ]
        let transfers = tracks.compactMap(LibraryItemTransfer.init)

        LibraryItemTransfer.copyToPasteboard(transfers)

        let pasteboard = NSPasteboard.general
        let libraryType = NSPasteboard.PasteboardType(UTType.jellyJamsLibraryItem.identifier)
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        let names = try items.map { item -> String in
            let data = try XCTUnwrap(item.data(forType: libraryType))
            return try JSONDecoder().decode(LibraryItemTransfer.self, from: data).item.displayName
        }
        XCTAssertEqual(names, ["First", "Second"])
    }

    func testAPlaylistCopyCarriesNoText() throws {
        let playlist = BaseItemDto(id: "playlist-1", name: "Bad Mix", type: .playlist)
        let transfer = try XCTUnwrap(LibraryItemTransfer(item: playlist))

        LibraryItemTransfer.copyToPasteboard([transfer])

        let pasteboard = NSPasteboard.general
        let libraryType = NSPasteboard.PasteboardType(UTType.jellyJamsLibraryItem.identifier)
        XCTAssertNotNil(pasteboard.data(forType: libraryType))
        XCTAssertNil(pasteboard.string(forType: .string))
    }
}
#endif