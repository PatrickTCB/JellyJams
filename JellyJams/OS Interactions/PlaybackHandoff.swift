#if !os(tvOS)
import Foundation

/// The Handoff contract for "move this listen to another device".
///
/// While music plays, the app publishes an ``NSUserActivity`` carrying its
/// handover identity — the server and user fingerprints and this install's id.
/// Another device signed into the same account sees the Now Playing card;
/// tapping it delivers the activity here, and this device finds the source
/// on the LAN and adopts its live session over `POST /takeover`.
///
/// The activity also names the library item the listen is anchored on — the
/// album, artist or playlist playback started from, or the current track's
/// album when it began anywhere else (Instant Mix, Text to Tunes, a song
/// row, Siri). Current builds carry it for the card's title and so an
/// *older* receiver still opens the item the way it used to; a modern
/// receiver never reads it — if the takeover fails the app simply opened,
/// and that's that. Only identifiers travel: the adopting device resolves
/// the session against its own signed-in server, the way every pushed stub
/// does (see ``BaseItemDto/albumNavigationItem``). tvOS has no Handoff, so
/// none of this is compiled there.
enum PlaybackHandoff {
    /// The activity type advertised in `NSUserActivityTypes` and matched on
    /// continuation (`onContinueUserActivity` on iOS, ``MacAppDelegate`` on
    /// macOS).
    static let activityType = "net.aseriesoftubes.JellyJams.playback"

    private static let itemIDKey = "itemID"
    private static let itemTypeKey = "itemType"
    private static let itemNameKey = "itemName"
    private static let serverFingerprintKey = "handoverServerFingerprint"
    private static let userFingerprintKey = "handoverUserFingerprint"
    private static let instanceKey = "handoverInstance"

    /// The source device's handover identity, carried alongside the anchored
    /// item so a continuation can find the live session on the LAN and adopt
    /// it rather than merely opening the item. Tiny by design — just the
    /// server and user fingerprints and the source's install id, never the
    /// queue. Both must match the receiver: the handover is same-user only,
    /// whatever the source's open-to-network setting says.
    struct HandoverPayload: Equatable, Sendable {
        let serverFingerprint: String
        let userFingerprint: String
        let instance: String
    }

    /// The item kinds a Handoff can open — the collections the library has a
    /// detail screen for. A source of any other kind falls back to the album.
    private static let navigableTypes: [ItemType] = [.musicAlbum, .musicArtist, .playlist]

    /// Where the activity should point: the named source when it is a
    /// collection the library can open, else the current track's album. Nil
    /// when there is nothing to anchor on.
    static func target(source: BaseItemDto?, currentItem: BaseItemDto?) -> BaseItemDto? {
        if let source, source.id != nil, let type = source.itemType, navigableTypes.contains(type) {
            return source
        }
        return currentItem?.albumNavigationItem
    }

    /// Writes the target into the activity the system is about to hand off.
    /// Called by the SwiftUI `userActivity` modifier, which the system invokes
    /// again right before continuation, so the payload is always the listen's
    /// current anchor rather than a stale snapshot. When a handover identity
    /// is given it rides along so a continuing device can move the live
    /// session; the anchor remains for the Handoff card title and older
    /// receivers.
    static func configure(_ activity: NSUserActivity, target: BaseItemDto?, handover: HandoverPayload? = nil) {
        activity.isEligibleForHandoff = true
        var info: [String: Any] = [:]
        if let target, let id = target.id, let type = target.itemType {
            activity.title = target.displayName
            info[itemIDKey] = id
            info[itemTypeKey] = type.rawValue
            info[itemNameKey] = target.displayName
        } else {
            activity.title = nil
        }
        if let handover {
            info[serverFingerprintKey] = handover.serverFingerprint
            info[userFingerprintKey] = handover.userFingerprint
            info[instanceKey] = handover.instance
        }
        activity.userInfo = info
    }

    /// The source identity a delivered activity carries, or nil when it
    /// predates handover (or came from a build without it, including the
    /// single-fingerprint builds) — no takeover is possible from such an
    /// activity, so the app just opens where it opens.
    static func handoverPayload(from activity: NSUserActivity) -> HandoverPayload? {
        guard let info = activity.userInfo,
              let serverFingerprint = info[serverFingerprintKey] as? String, !serverFingerprint.isEmpty,
              let userFingerprint = info[userFingerprintKey] as? String, !userFingerprint.isEmpty,
              let instance = info[instanceKey] as? String, !instance.isEmpty
        else { return nil }
        return HandoverPayload(
            serverFingerprint: serverFingerprint,
            userFingerprint: userFingerprint,
            instance: instance
        )
    }
}
#endif
