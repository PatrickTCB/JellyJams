import XCTest
@testable import JellyJams

@MainActor
final class SessionStoreTests: XCTestCase {
    func testNormalizesCommonServerAddresses() throws {
        XCTAssertEqual(
            try SessionStore.normalizeServerURL(" jellyfin.example.com:8096/web/ ").absoluteString,
            "http://jellyfin.example.com:8096"
        )
        XCTAssertEqual(
            try SessionStore.normalizeServerURL("HTTPS://example.com/jellyfin/web///").absoluteString,
            "https://example.com/jellyfin"
        )
    }

    func testRejectsUnsupportedOrAmbiguousServerAddresses() {
        for address in [
            "",
            "ftp://example.com",
            "https://user:password@example.com",
            "https://example.com?token=secret",
            "https://example.com/#fragment",
        ] {
            XCTAssertThrowsError(try SessionStore.normalizeServerURL(address), address)
        }
    }

    /// The sign-out reset takes the device identity too: a new id is
    /// generated and persisted, so the next sign-in appears on the server as
    /// a brand-new device — what a fresh install would present.
    func testRegeneratingTheDeviceIdentityTakesANewOneAndPersistsIt() {
        let key = DeviceInfo.deviceIdDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let store = SessionStore()
        let old = store.deviceInfo.deviceId

        store.regenerateDeviceIdentity()

        XCTAssertNotEqual(store.deviceInfo.deviceId, old)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), store.deviceInfo.deviceId)
    }

    /// Sessions saved before ``StoredUser/serverId`` existed require a fresh
    /// sign-in, clearing the old entry quietly rather than reporting damage.
    func testRestoreClearsLegacySessionMissingServerId() {
        let currentUserKey = "jellyjams.currentUser"
        let savedUser = UserDefaults.standard.data(forKey: currentUserKey)
        defer {
            if let savedUser {
                UserDefaults.standard.set(savedUser, forKey: currentUserKey)
            } else {
                UserDefaults.standard.removeObject(forKey: currentUserKey)
            }
        }

        let legacyJSON = Data(#"{"id":"user-id","name":"Legacy User","serverURL":"https://example.com/jellyfin","serverName":"Home"}"#.utf8)
        UserDefaults.standard.set(legacyJSON, forKey: currentUserKey)

        let store = SessionStore()
        store.restore()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(store.currentUser)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(UserDefaults.standard.data(forKey: currentUserKey))
    }
}
