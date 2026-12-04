import CryptoKit
import Foundation
import OSLog

/// The credential format of the handover API: the access token a device
/// presents to another's server is sealed with AES-GCM under a key baked
/// into the app at build time, so a passing capture of the LAN shows an
/// opaque blob rather than a live Jellyfin token.
///
/// The key is a build secret, not a private one: it comes from the
/// `HANDOVER_AUTH_KEY` / `HANDOVER_AUTH_KV` build settings, and anyone who
/// unpacks a released binary can recover it. That is the accepted shape of
/// the defence — it breaks opportunistic sniffing and tools that mine
/// public sources for credentials, which is the right armour for a
/// short-lived token that only ever crosses a listener's own network.
/// Identity stays where it was: the sealed token still answers the same
/// server-backed `/Users/Me` check behind ``HandoverAuthenticator``.
struct HandoverAuthKey {
    /// The key generation, sent with every request as `KV` so a peer that
    /// cannot open a credential can tell a rotated key from garbage.
    let version: Int
    private let material: SymmetricKey

    /// Reads the build setting: exactly 32 bytes of hex beside a positive
    /// version. Anything else fails — an empty value, a wrong length, and
    /// XcodeGen's unsubstituted `${HANDOVER_AUTH_KEY}` placeholder alike,
    /// which is how a build made without the release secret stands the
    /// feature down instead of shipping a known default key.
    init?(hex: String, version: Int) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard version > 0, trimmed.count == 64, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        let characters = Array(trimmed)
        var bytes = [UInt8](repeating: 0, count: 32)
        for offset in 0 ..< 32 {
            guard let byte = UInt8(String(characters[offset * 2 ... offset * 2 + 1]), radix: 16) else { return nil }
            bytes[offset] = byte
        }
        self.version = version
        material = SymmetricKey(data: Data(bytes))
    }

    /// The key this build shipped with, from the Info.plist entries the
    /// build settings substitute. A nil read logs once, naming the shape of
    /// the problem — never the key itself — so a stood-down build says why
    /// in the console instead of vanishing silently.
    static func fromBundle() -> HandoverAuthKey? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "HandoverAuthKey") as? String) ?? ""
        let kv = (Bundle.main.object(forInfoDictionaryKey: "HandoverAuthKV") as? String) ?? ""
        guard let version = Int(kv) else {
            handoverLogger.notice("Handover stands down: HandoverAuthKV is not an integer (\"\(kv, privacy: .public)\")")
            return nil
        }
        if let key = HandoverAuthKey(hex: raw, version: version) { return key }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let shape: String
        if version <= 0 {
            shape = "the key version \(version) is not positive"
        } else if trimmed.isEmpty {
            shape = "the build carries no key"
        } else if trimmed.contains("${") {
            shape = "the build-setting placeholder was never substituted"
        } else if trimmed.count != 64 {
            shape = "the key is \(trimmed.count) hex characters; exactly 64 (32 bytes) is required"
        } else {
            shape = "the key is not hex"
        }
        handoverLogger.notice("Handover stands down: \(shape, privacy: .public)")
        return nil
    }

    /// "base64url(nonce ‖ ciphertext ‖ tag)" — the whole sealed box in the
    /// URL-safe alphabet, which needs no escaping inside a quoted header
    /// parameter. Nil only where AES itself declines, never in practice.
    func pack(token: String) -> String? {
        guard let box = try? AES.GCM.seal(Data(token.utf8), using: material),
              let combined = box.combined
        else { return nil }
        return Self.base64URL(combined)
    }

    /// Opens a peer's credential. The version answer is checked before any
    /// crypto runs: it is the peer's own claim of what key it holds, so an
    /// outdated build reads as a version story rather than a failed open.
    func unpack(_ packed: String, claiming claimedVersion: Int) -> Result<String, HandoverCredentialFailure> {
        guard claimedVersion == version else {
            return .failure(.unknownKeyVersion(claimedVersion))
        }
        guard let sealedData = Self.data(fromBase64URL: packed),
              let box = try? AES.GCM.SealedBox(combined: sealedData),
              let opened = try? AES.GCM.open(box, using: material),
              let token = String(data: opened, encoding: .utf8)
        else {
            return .failure(.undecipherable)
        }
        return .success(token)
    }

    // MARK: - base64url

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    /// Tolerates an unpadded value — a hand-built curl request stays
    /// readable to the same parser the app's own clients produce.
    private static func data(fromBase64URL string: String) -> Data? {
        var standard = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = standard.count % 4
        if padding > 0 { standard += String(repeating: "=", count: 4 - padding) }
        return Data(base64Encoded: standard)
    }
}

/// Why a presented credential could not be read, and the reason a refusal
/// travels with — so the asking device can say *what* skewed rather than
/// shrugging at a bare 401.
enum HandoverCredentialFailure: Equatable, Error {
    case unknownKeyVersion(Int)
    case undecipherable

    var wireReason: String {
        switch self {
        case .unknownKeyVersion: return "key-version"
        case .undecipherable: return "undecipherable"
        }
    }
}

/// The key this build released with, read lazily from the bundle. The app
/// never replaces it; tests install a fixed one. Every gate asks here —
/// advertising, browsing, sealing, opening — so nil reads once and for all
/// as "this build has no handover".
enum HandoverKeys {
    nonisolated(unsafe) static var configured: HandoverAuthKey? = HandoverAuthKey.fromBundle()
}
