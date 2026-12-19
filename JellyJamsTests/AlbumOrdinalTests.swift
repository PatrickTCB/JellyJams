import XCTest
@testable import JellyJams

/// ``AlbumOrdinal`` is pure parsing plus the clamping pickup, so these tests
/// run on every platform — macOS included — with no simulator and no network.
/// The spec example lives in ``testPickClampsPastTheEndToTheLastAlbum``: an
/// artist with 2 albums asked for their 51st gets their 2nd.
final class AlbumOrdinalTests: XCTestCase {

    // MARK: Digit forms

    func testDigitOrdinalsParseToTheirNumber() {
        XCTAssertEqual(AlbumOrdinal.parse("1st"), 1)
        XCTAssertEqual(AlbumOrdinal.parse("2nd"), 2)
        XCTAssertEqual(AlbumOrdinal.parse("3rd"), 3)
        XCTAssertEqual(AlbumOrdinal.parse("4th"), 4)
        XCTAssertEqual(AlbumOrdinal.parse("11th"), 11)
        XCTAssertEqual(AlbumOrdinal.parse("12th"), 12)
        XCTAssertEqual(AlbumOrdinal.parse("13th"), 13)
        XCTAssertEqual(AlbumOrdinal.parse("51st"), 51)
        XCTAssertEqual(AlbumOrdinal.parse("52nd"), 52)
        XCTAssertEqual(AlbumOrdinal.parse("53rd"), 53)
        XCTAssertEqual(AlbumOrdinal.parse("100th"), 100)
    }

    func testBareDigitsParse() {
        XCTAssertEqual(AlbumOrdinal.parse("7"), 7)
    }

    // MARK: Word forms

    func testSingleWordOrdinals() {
        XCTAssertEqual(AlbumOrdinal.parse("first"), 1)
        XCTAssertEqual(AlbumOrdinal.parse("second"), 2)
        XCTAssertEqual(AlbumOrdinal.parse("third"), 3)
        XCTAssertEqual(AlbumOrdinal.parse("ninth"), 9)
        XCTAssertEqual(AlbumOrdinal.parse("tenth"), 10)
        XCTAssertEqual(AlbumOrdinal.parse("eleventh"), 11)
        XCTAssertEqual(AlbumOrdinal.parse("twelfth"), 12)
        XCTAssertEqual(AlbumOrdinal.parse("nineteenth"), 19)
        XCTAssertEqual(AlbumOrdinal.parse("twentieth"), 20)
        XCTAssertEqual(AlbumOrdinal.parse("fiftieth"), 50)
        XCTAssertEqual(AlbumOrdinal.parse("ninetieth"), 90)
        XCTAssertEqual(AlbumOrdinal.parse("hundredth"), 100)
        XCTAssertEqual(AlbumOrdinal.parse("thousandth"), 1_000)
    }

    func testCompositeWordOrdinals() {
        XCTAssertEqual(AlbumOrdinal.parse("twenty first"), 21)
        XCTAssertEqual(AlbumOrdinal.parse("thirty-second"), 32)
        XCTAssertEqual(AlbumOrdinal.parse("ninety ninth"), 99)
        XCTAssertEqual(AlbumOrdinal.parse("one hundred and fifth"), 105)
        XCTAssertEqual(AlbumOrdinal.parse("two thousand and first"), 2_001)
    }

    // MARK: Routing safety net

    func testLatestAndNewestReadAsFirst() {
        // Siri can bind the latest-album phrase to the free-text position
        // slot; position 1 in premiere-date order is the latest album either
        // way, so both routings play the same record.
        XCTAssertEqual(AlbumOrdinal.parse("latest"), 1)
        XCTAssertEqual(AlbumOrdinal.parse("newest"), 1)
    }

    // MARK: Normalisation

    func testCaseAndWhitespaceAreIgnored() {
        XCTAssertEqual(AlbumOrdinal.parse("  Third  "), 3)
        XCTAssertEqual(AlbumOrdinal.parse("FIFTY-FIRST"), 51)
        XCTAssertEqual(AlbumOrdinal.parse("Second"), 2)
    }

    // MARK: Rejections

    func testUnparseableTextReturnsNil() {
        XCTAssertNil(AlbumOrdinal.parse("banana"))
        XCTAssertNil(AlbumOrdinal.parse(""))
        XCTAssertNil(AlbumOrdinal.parse("   "))
        XCTAssertNil(AlbumOrdinal.parse("zeroth"))
        XCTAssertNil(AlbumOrdinal.parse("0th"))
        XCTAssertNil(AlbumOrdinal.parse("0"))
        XCTAssertNil(AlbumOrdinal.parse("st"))
    }

    /// Words that merely end in an ordinal suffix ("first" ends in "st")
    /// must reach the word table, not the digit branch.
    func testOrdinalWordsEndingInSuffixLettersStillParse() {
        XCTAssertEqual(AlbumOrdinal.parse("first"), 1)
        XCTAssertEqual(AlbumOrdinal.parse("second"), 2)
        XCTAssertEqual(AlbumOrdinal.parse("third"), 3)
        XCTAssertEqual(AlbumOrdinal.parse("fourth"), 4)
    }

    // MARK: Clamping pickup

    func testPickTakesTheRequestedPosition() {
        let albums = ["Newest", "Middle", "Oldest"]
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 1), "Newest")
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 2), "Middle")
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 3), "Oldest")
    }

    func testPickClampsPastTheEndToTheLastAlbum() {
        // The spec: 2 albums, asked for the 51st, get album number 2.
        let albums = ["Newest", "Oldest"]
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 51), "Oldest")
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 3), "Oldest")
        XCTAssertEqual(AlbumOrdinal.pick(from: albums, at: 2), "Oldest")
    }

    func testPickFromAnEmptyCatalogueReturnsNil() {
        XCTAssertNil(AlbumOrdinal.pick(from: [String](), at: 1))
        XCTAssertNil(AlbumOrdinal.pick(from: [String](), at: 51))
    }

    func testPickRejectsPositionsBelowOne() {
        XCTAssertNil(AlbumOrdinal.pick(from: ["Only"], at: 0))
        XCTAssertNil(AlbumOrdinal.pick(from: ["Only"], at: -1))
    }

    // MARK: Whole-request splitting

    func testParseRequestSplitsOrdinalFromArtist() {
        let parsed = AlbumOrdinal.parseRequest("third album by Architects")
        XCTAssertEqual(parsed?.position, 3)
        XCTAssertEqual(parsed?.artistName, "Architects")
    }

    func testParseRequestHandlesDigitOrdinals() {
        let parsed = AlbumOrdinal.parseRequest("51st album by Architects")
        XCTAssertEqual(parsed?.position, 51)
        XCTAssertEqual(parsed?.artistName, "Architects")
    }

    func testParseRequestHandlesCompositeOrdinalsAndFrom() {
        let parsed = AlbumOrdinal.parseRequest("twenty-first album from Architects")
        XCTAssertEqual(parsed?.position, 21)
        XCTAssertEqual(parsed?.artistName, "Architects")
    }

    func testParseRequestReadsLatestAsFirst() {
        let parsed = AlbumOrdinal.parseRequest("latest album by Architects")
        XCTAssertEqual(parsed?.position, 1)
        XCTAssertEqual(parsed?.artistName, "Architects")
    }

    func testParseRequestStripsALeakedThe() {
        let parsed = AlbumOrdinal.parseRequest("the third album by Architects")
        XCTAssertEqual(parsed?.position, 3)
        XCTAssertEqual(parsed?.artistName, "Architects")
    }

    func testParseRequestMatchesMarkersCaseInsensitivelyAndPreservesArtistCase() {
        let parsed = AlbumOrdinal.parseRequest("Third Album By ARCHITECTS")
        XCTAssertEqual(parsed?.position, 3)
        XCTAssertEqual(parsed?.artistName, "ARCHITECTS")
    }

    func testParseRequestKeepsMultiWordArtistNames() {
        let parsed = AlbumOrdinal.parseRequest("second album by Sleep Token")
        XCTAssertEqual(parsed?.position, 2)
        XCTAssertEqual(parsed?.artistName, "Sleep Token")
    }

    func testParseRequestRejectsNonOrdinalSpans() {
        XCTAssertNil(AlbumOrdinal.parseRequest("album For All Kings"))
        XCTAssertNil(AlbumOrdinal.parseRequest("song Whiplash"))
        XCTAssertNil(AlbumOrdinal.parseRequest("banana album by Architects"))
        XCTAssertNil(AlbumOrdinal.parseRequest("third album by"))
        XCTAssertNil(AlbumOrdinal.parseRequest(""))
    }
}
