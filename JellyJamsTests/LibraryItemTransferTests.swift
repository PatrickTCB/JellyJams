#if !os(tvOS)
import Foundation
import JellyfinAPI
import XCTest
@testable import JellyJams

/// The drag-and-paste payload's mapping from a library item to what travels:
/// which kinds are accepted at all, and the text another app pastes — a song
/// as "Song by Artist on Album", an album as "Album by Artist", an artist as
/// its name, a playlist as nothing.
final class LibraryItemTransferTests: XCTestCase {
    private func song(
        name: String = "Bad Song",
        artists: [String]? = ["Bad Artist"],
        album: String? = "Bad Songs"
    ) -> BaseItemDto {
        BaseItemDto(
            album: album,
            artists: artists,
            id: "song-1",
            name: name,
            type: .audio
        )
    }

    // MARK: - Accepted kinds

    func testSongsAlbumsArtistsAndPlaylistsWithIdsAreAccepted() {
        for type in [ItemType.audio, .musicAlbum, .musicArtist, .playlist] {
            XCTAssertNotNil(LibraryItemTransfer(item: TestFixtures.item(id: "item-1", type: type)), "\(type)")
        }
    }

    func testGenresAndOtherKindsAreNotAccepted() {
        for type in [ItemType.musicGenre, .genre, .video, .movie] {
            XCTAssertNil(LibraryItemTransfer(item: TestFixtures.item(id: "item-1", type: type)), "\(type)")
        }
    }

    func testAnItemWithoutAnIdIsNotAccepted() {
        XCTAssertNil(LibraryItemTransfer(item: BaseItemDto(name: "No Id", type: .audio)))
    }

    // MARK: - Text representation

    func testASongPastesAsSongByArtistOnAlbum() {
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: song()), "Bad Song by Bad Artist on Bad Songs")
    }

    func testASongWithoutAnAlbumDropsTheOnClause() {
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: song(album: nil)), "Bad Song by Bad Artist")
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: song(album: "")), "Bad Song by Bad Artist")
    }

    func testASongWithoutAnArtistDropsTheByClause() {
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: song(artists: nil)), "Bad Song on Bad Songs")
    }

    func testASongWithSeveralArtistsJoinsThem() {
        XCTAssertEqual(
            LibraryItemTransfer.pasteText(for: song(artists: ["Bad Artist", "Worse Artist"])),
            "Bad Song by Bad Artist, Worse Artist on Bad Songs"
        )
    }

    func testAnAlbumPastesAsAlbumByAlbumArtist() {
        let album = BaseItemDto(
            albumArtist: "Bad Artist",
            id: "album-1",
            name: "Bad Songs",
            type: .musicAlbum
        )
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: album), "Bad Songs by Bad Artist")
    }

    func testAnAlbumWithoutAnAlbumArtistFallsBackToItsArtists() {
        let album = BaseItemDto(
            artists: ["Bad Artist"],
            id: "album-1",
            name: "Bad Songs",
            type: .musicAlbum
        )
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: album), "Bad Songs by Bad Artist")
    }

    func testAnArtistPastesAsItsName() {
        let artist = TestFixtures.item(id: "artist-1", name: "Bad Artist", type: .musicArtist)
        XCTAssertEqual(LibraryItemTransfer.pasteText(for: artist), "Bad Artist")
    }

    func testAPlaylistHasNoTextRepresentation() {
        let playlist = TestFixtures.item(id: "playlist-1", name: "Bad Mix", type: .playlist)
        XCTAssertNil(LibraryItemTransfer.pasteText(for: playlist))
        XCTAssertNil(LibraryItemTransfer(item: playlist)?.pasteText)
    }

    // MARK: - Codable round trip

    func testTheItemSurvivesThePasteboardRoundTrip() throws {
        let transfer = try XCTUnwrap(LibraryItemTransfer(item: song()))
        let data = try JSONEncoder().encode(transfer)
        let decoded = try JSONDecoder().decode(LibraryItemTransfer.self, from: data)
        XCTAssertEqual(decoded, transfer)
        XCTAssertEqual(decoded.item.id, "song-1")
        XCTAssertEqual(decoded.item.name, "Bad Song")
        XCTAssertEqual(decoded.item.itemType, .audio)
    }

    // MARK: - Selection

    func testSelectedTransfersKeepListOrderAndDropUnselectedRows() {
        let entries = [
            TrackEntry(id: "song-1", item: song(name: "First")),
            TrackEntry(id: "song-2", item: song(name: "Second")),
            TrackEntry(id: "song-3", item: song(name: "Third")),
        ].compactMap { $0 }
        let transfers = LibraryItemTransfer.selected(entries, in: ["song-3", "song-1"])
        XCTAssertEqual(transfers.map(\.item.name), ["First", "Third"])
    }

    func testAnEmptySelectionCopiesNothing() {
        let entries = [TrackEntry(id: "song-1", item: song())].compactMap { $0 }
        XCTAssertTrue(LibraryItemTransfer.selected(entries, in: []).isEmpty)
    }
}
#endif