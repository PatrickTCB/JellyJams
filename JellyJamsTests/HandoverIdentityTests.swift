import Network
import XCTest
@testable import JellyJams

@MainActor
final class HandoverIdentityTests: XCTestCase {
    func testFingerprintIsStableForTheSameAccountAndServer() {
        let url = URL(string: "http://nas.local:8096")!
        let first = HandoverIdentity.fingerprint(userId: "user-1", serverURL: url)
        let second = HandoverIdentity.fingerprint(userId: "user-1", serverURL: url)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 32)
        XCTAssertTrue(first.allSatisfy { $0.isHexDigit })
    }

    func testFingerprintSeparatesUsersAndServers() {
        let url = URL(string: "http://nas.local:8096")!
        let otherURL = URL(string: "http://elsewhere.local:8096")!
        let base = HandoverIdentity.fingerprint(userId: "user-1", serverURL: url)
        XCTAssertNotEqual(base, HandoverIdentity.fingerprint(userId: "user-2", serverURL: url))
        XCTAssertNotEqual(base, HandoverIdentity.fingerprint(userId: "user-1", serverURL: otherURL))
    }

    /// The address variants a user might type normalize to one server, so
    /// two devices signed into "the same server" meet even when they typed
    /// it differently.
    func testFingerprintMatchesAcrossNormalizedAddressVariants() throws {
        let plain = try SessionStore.normalizeServerURL("nas.local:8096")
        let slashed = try SessionStore.normalizeServerURL("http://nas.local:8096/")
        XCTAssertEqual(
            HandoverIdentity.fingerprint(userId: "user-1", serverURL: plain),
            HandoverIdentity.fingerprint(userId: "user-1", serverURL: slashed)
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

    func testMenuLabelCombinesAndTruncates() {
        var device = HandoverDevice(
            id: "d", name: "14", deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: 9), lastActive: Date()
        )
        device.previewTitle = "Song Name"
        device.previewArtist = "Artist Name"
        // "14 - Song Name by Artist Name" capped at the limit + ellipsis.
        let full = "14 - Song Name by Artist Name"
        let limit = HandoverDevicesMenu.labelCharacterLimit
        XCTAssertEqual(HandoverDevicesMenu.label(for: device), String(full.prefix(limit)) + "…")

        device.previewTitle = nil
        device.previewArtist = nil
        XCTAssertEqual(HandoverDevicesMenu.label(for: device), "14")
    }
}
