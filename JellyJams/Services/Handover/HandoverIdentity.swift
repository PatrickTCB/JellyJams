import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The identity a Jelly Jams client presents to other devices on the LAN:
/// which server and account it belongs to (the two fingerprints), what kind
/// of device it is, and what it is called.
///
/// The fingerprints scope discovery, not security: `fps` is the MD5 of the
/// Jellyfin server id (`Id` from `/System/Info/Public`) and `fpu` the MD5 of
/// the signed-in user id, so two devices meet whenever they are signed into
/// the same server — across Apple IDs and regardless of the address each
/// device used to reach it (`localhost`, LAN IP, `.local`, etc.) — and see
/// each other's sessions when they also share the user, or when the source
/// has opened control to every user on the network (the `open` TXT flag).
/// Authentication is a separate check (the presented access token, verified
/// by the server), relaxed only for the routes the open flag opens.
enum HandoverIdentity {
    /// The Bonjour service type every client advertises and browses.
    static let serviceType = "_jellyjams._tcp"
    /// The wire protocol version, carried in TXT and every snapshot so a
    /// newer client can stand down from an older one it cannot talk to.
    /// Version 2 sealed the Authorization credential (``HandoverAuthKey``)
    /// and added the Infinite Queue switch to the snapshot. Version 3 added
    /// the `playItems` control: a controller's play actions start the listen
    /// on the controlled device, which an older source cannot apply. The
    /// `sid` TXT key and the snapshot's `listenId` — the launch-resume
    /// memory — are additive: an older peer ignores the key and decodes the
    /// field as nil, so they need no bump. Version 4 split the `fp` TXT key
    /// into `fps` (server) and `fpu` (user) and added `open`: discovery now
    /// scopes by server, with the user match required only while the source
    /// keeps control to its own account — a split an older peer's `fp`
    /// filter cannot read.
    static let protocolVersion = 4

    /// The server scope every device on the same Jellyfin instance shares,
    /// keyed by the server's own id rather than the address each client
    /// typed, so devices reaching the same instance over different hosts
    /// (e.g. `localhost` vs a LAN IP or `.local` hostname) fingerprint
    /// identically. Published as `fps` in TXT.
    static func serverFingerprint(serverId: String) -> String {
        md5Hex(serverId)
    }

    /// The account scope two devices share when signed into the same
    /// Jellyfin user. Published as `fpu` in TXT: a controller compares it
    /// against its own to know whether the session belongs to its account —
    /// the same-user handover (takeover) is offered only when it matches.
    static func userFingerprint(userId: String) -> String {
        md5Hex(userId)
    }

    private static func md5Hex(_ value: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The default name this device shows in other devices' menus when no
    /// custom handover name is set — the same name it presents to the Jellyfin
    /// server.
    @MainActor
    static var deviceName: String { DeviceInfo.current().deviceName }

    /// What kind of device this is, for the menu's icon: `iphone`, `ipad`,
    /// `appletv`, `macbook`, `macmini`, `macstudio`, `macpro`, or
    /// `desktopcomputer` when the Mac model cannot be told apart.
    @MainActor
    static var deviceClass: String {
        #if os(iOS)
        return UIDevice.current.model == "iPad" ? "ipad" : "iphone"
        #elseif os(tvOS)
        return "appletv"
        #else
        return macDeviceClass(modelIdentifier: macModelIdentifier)
        #endif
    }

    /// The SF Symbol naming a device class in the handover menu. Anything
    /// not a phone, tablet, TV, MacBook, Mac mini, or Mac Studio falls back to
    /// the tape reel.
    static func symbol(for deviceClass: String) -> String {
        switch deviceClass {
        case "iphone": return "iphone"
        case "ipad": return "ipad"
        case "appletv": return "appletv"
        case "macmini": return "macmini"
        case "macstudio": return "macstudio"
        case "macbook": return "macbook"
        default: return "recordingtape"
        }
    }

    /// Maps a Mac model identifier (`hw.model`) to a device class. Best
    /// effort by design: Apple Silicon identifiers are generic ("Mac14,13"),
    /// so only known models resolve to a specific shape and everything else
    /// is a desktop. The table is pure so it can be unit-tested without a
    /// Mac of each kind to hand.
    static func macDeviceClass(modelIdentifier: String) -> String {
        if modelIdentifier.hasPrefix("MacBook") { return "macbook" }
        if modelIdentifier.hasPrefix("Macmini") { return "macmini" }
        if modelIdentifier.hasPrefix("MacPro") { return "macpro" }
        if modelIdentifier.hasPrefix("iMac") { return "desktopcomputer" }
        switch modelIdentifier {
        // Mac Studio: M1 Max/Ultra, M2 Max/Ultra.
        case "Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14":
            return "macstudio"
        // Mac Pro (2023).
        case "Mac14,8":
            return "macpro"
        // MacBook Air (M2), MacBook Pro/Air (M3), MacBook Pro (M4).
        case "Mac14,2", "Mac14,15",
             "Mac15,3", "Mac15,6", "Mac15,7", "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11",
             "Mac15,12", "Mac15,13",
             "Mac16,1", "Mac16,5", "Mac16,6", "Mac16,7", "Mac16,8":
            return "macbook"
        default:
            return "desktopcomputer"
        }
    }

    #if os(macOS)
    /// The Mac model identifier, e.g. "MacBookPro18,3" or "Mac14,13".
    static var macModelIdentifier: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    #endif
}
