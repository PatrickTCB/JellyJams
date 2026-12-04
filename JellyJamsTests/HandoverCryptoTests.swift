import XCTest
@testable import JellyJams

/// The sealed Authorization credential: pack/unpack and its failures, and
/// the strict parse of the build setting that decides whether a build has
/// a handover at all — anything unreadable, XcodeGen's leftover placeholder
/// included, means no key rather than a default one.
final class HandoverCryptoTests: XCTestCase {
    private let key = TestFixtures.handoverAuthKey

    // MARK: - Sealing and opening

    func testPackRoundTripsThroughUnpack() throws {
        let packed = try XCTUnwrap(key.pack(token: "abc123"))
        XCTAssertEqual(try key.unpack(packed, claiming: key.version).get(), "abc123")
    }

    /// The nonce is fresh per seal, and every sealing opens back.
    func testEachSealIsItsOwnBlob() throws {
        let first = try XCTUnwrap(key.pack(token: "abc123"))
        let second = try XCTUnwrap(key.pack(token: "abc123"))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try key.unpack(first, claiming: key.version).get(), "abc123")
        XCTAssertEqual(try key.unpack(second, claiming: key.version).get(), "abc123")
    }

    /// The URL-safe alphabet is what lets the blob sit inside a quoted
    /// header parameter with nothing to escape.
    func testPackedCredentialNeedsNoEscaping() throws {
        let packed = try XCTUnwrap(key.pack(token: "a+token/with=odd:chars"))
        XCTAssertFalse(packed.contains("\""))
        XCTAssertFalse(packed.contains(","))
        XCTAssertFalse(packed.contains("+"))
        XCTAssertFalse(packed.contains("/"))
        XCTAssertEqual(try key.unpack(packed, claiming: key.version).get(), "a+token/with=odd:chars")
    }

    func testTamperedCredentialFailsToOpen() throws {
        let packed = try XCTUnwrap(key.pack(token: "abc123"))
        // Flip a character in the middle of the box (past the nonce): the
        // tag check is what rejects it.
        let index = packed.index(packed.startIndex, offsetBy: 24)
        let replacement: Character = packed[index] == "A" ? "B" : "A"
        let tampered = packed.replacingCharacters(in: index ... index, with: String(replacement))
        XCTAssertEqual(
            key.unpack(tampered, claiming: key.version),
            .failure(.undecipherable)
        )
    }

    func testGarbageCredentialFailsToOpen() {
        XCTAssertEqual(key.unpack("%%not base64%%", claiming: key.version), .failure(.undecipherable))
        XCTAssertEqual(key.unpack("", claiming: key.version), .failure(.undecipherable))
        XCTAssertEqual(key.unpack("AAAA", claiming: key.version), .failure(.undecipherable))
    }

    /// A hand-built request without the padding `Data.base64EncodedString`
    /// produces still opens.
    func testUnpaddedCredentialStillOpens() throws {
        var packed = try XCTUnwrap(key.pack(token: "abc123"))
        while packed.hasSuffix("=") { packed.removeLast() }
        XCTAssertEqual(try key.unpack(packed, claiming: key.version).get(), "abc123")
    }

    // MARK: - Key versioning

    /// The claimed version is checked before any crypto: a skew reads as a
    /// version story even beside a blob the key could otherwise open.
    func testUnknownKeyVersionIsNamedBeforeCryptoRuns() throws {
        let packed = try XCTUnwrap(key.pack(token: "abc123"))
        XCTAssertEqual(
            key.unpack(packed, claiming: key.version + 1),
            .failure(.unknownKeyVersion(key.version + 1))
        )
    }

    /// A different key of the same generation — the other device was built
    /// from a different secret — fails as undecipherable, not as a crash.
    func testForeignKeyCannotOpen() throws {
        let foreign = try XCTUnwrap(HandoverAuthKey(
            hex: "010102030405060708090a0b0c0d0e0f0f0e0d0c0b0a09080706050403020100",
            version: key.version
        ))
        let packed = try XCTUnwrap(key.pack(token: "abc123"))
        XCTAssertEqual(foreign.unpack(packed, claiming: key.version), .failure(.undecipherable))
    }

    // MARK: - Build-setting parsing

    /// Only 32 bytes of hex beside a positive version is a key. Empty
    /// values, XcodeGen's unsubstituted placeholder, wrong lengths and
    /// version 0 all read as "no handover in this build".
    func testUnreadableBuildSettingsMeanNoKey() {
        XCTAssertNil(HandoverAuthKey(hex: "", version: 1))
        XCTAssertNil(HandoverAuthKey(hex: "${HANDOVER_AUTH_KEY}", version: 1))
        XCTAssertNil(HandoverAuthKey(hex: "0f0e", version: 1))
        XCTAssertNil(HandoverAuthKey(hex: String(repeating: "z", count: 64), version: 1))
        XCTAssertNil(HandoverAuthKey(hex: String(repeating: "0f", count: 32), version: 0))
        // Whitespace and case are tolerated; they are copy-paste artifacts.
        XCTAssertNotNil(HandoverAuthKey(hex: " \(String(repeating: "0F", count: 32))\n", version: 1))
    }

    // MARK: - Header parsing

    func testCredentialParameterParsing() {
        // The sealed form parses into both parameters…
        XCTAssertEqual(
            HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Enc="sGlFc", KV="2""#),
            HandoverHTTPServer.PresentedCredential(packed: "sGlFc", keyVersion: 2)
        )
        // …and nothing else does. The plaintext `Token=` shape of older
        // builds is deliberately unreadable here.
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Token="abc123""#))
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: "Bearer abc123"))
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: nil))
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Enc="", KV="1""#))
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Enc="x""#))
        XCTAssertNil(HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Enc="x", KV="two""#))
        // A quoted value is taken verbatim — nothing to escape, nothing
        // trimmed. The app's own base64url blobs never contain a comma;
        // one planted by hand fails later at the tag, not in the parse.
        XCTAssertEqual(
            HandoverHTTPServer.credential(fromAuthorization: #"MediaBrowser Enc="a b", KV="7""#),
            HandoverHTTPServer.PresentedCredential(packed: "a b", keyVersion: 7)
        )
    }
}
