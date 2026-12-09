import Network
import XCTest
@testable import JellyJams

@MainActor
final class HandoverIdentityTests: XCTestCase {
    func testFingerprintIsStableForTheSameAccountAndServer() {
        let first = HandoverIdentity.fingerprint(userId: "user-1", serverId: "server-1")
        let second = HandoverIdentity.fingerprint(userId: "user-1", serverId: "server-1")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 32)
        XCTAssertTrue(first.allSatisfy { $0.isHexDigit })
    }

    func testFingerprintSeparatesUsersAndServers() {
        let base = HandoverIdentity.fingerprint(userId: "user-1", serverId: "server-1")
        XCTAssertNotEqual(base, HandoverIdentity.fingerprint(userId: "user-2", serverId: "server-1"))
        XCTAssertNotEqual(base, HandoverIdentity.fingerprint(userId: "user-1", serverId: "server-2"))
    }

    /// A separator sits between user id and server id so boundary shifts
    /// (`"ab"+"c"` vs `"a"+"bc"`) cannot collide.
    func testFingerprintSeparatesUserAndServerBoundaries() {
        XCTAssertNotEqual(
            HandoverIdentity.fingerprint(userId: "ab", serverId: "c"),
            HandoverIdentity.fingerprint(userId: "a", serverId: "bc")
        )
    }

    func testMacDeviceClassMapping() {
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "MacBookPro18,3"), "macbook")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "MacBookAir10,1"), "macbook")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Mac14,2"), "macbook")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Macmini9,1"), "macmini")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Mac13,1"), "macstudio")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Mac14,13"), "macstudio")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Mac14,8"), "macpro")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "MacPro7,1"), "macpro")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "iMac21,1"), "desktopcomputer")
        // Unknown and generic identifiers fall back to a desktop.
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: "Mac99,99"), "desktopcomputer")
        XCTAssertEqual(HandoverIdentity.macDeviceClass(modelIdentifier: ""), "desktopcomputer")
    }

    func testDeviceClassSymbols() {
        XCTAssertEqual(HandoverIdentity.symbol(for: "iphone"), "iphone")
        XCTAssertEqual(HandoverIdentity.symbol(for: "ipad"), "ipad")
        XCTAssertEqual(HandoverIdentity.symbol(for: "appletv"), "appletv")
        XCTAssertEqual(HandoverIdentity.symbol(for: "macmini"), "macmini")
        XCTAssertEqual(HandoverIdentity.symbol(for: "macstudio"), "macstudio")
        XCTAssertEqual(HandoverIdentity.symbol(for: "macbook"), "macbook")
        // Anything else — iMac, Mac Pro, unknown — falls back to the tape.
        XCTAssertEqual(HandoverIdentity.symbol(for: "macpro"), "recordingtape")
        XCTAssertEqual(HandoverIdentity.symbol(for: "desktopcomputer"), "recordingtape")
        XCTAssertEqual(HandoverIdentity.symbol(for: "something-else"), "recordingtape")
    }

    func testPickerSubtitleCombinesTitleAndArtist() {
        var device = HandoverDevice(
            id: "d", name: "14", deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: 9), lastActive: Date()
        )
        device.previewTitle = "Song Name"
        device.previewArtist = "Artist Name"
        XCTAssertEqual(device.previewSubtitle, "Song Name by Artist Name")

        device.previewArtist = ""
        XCTAssertEqual(device.previewSubtitle, "Song Name")

        device.previewTitle = nil
        XCTAssertNil(device.previewSubtitle)
    }
}
