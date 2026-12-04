#if !os(tvOS)
import Foundation

/// The Handoff contract for "continue this listen on another device".
///
/// While music plays, the app publishes an ``NSUserActivity`` naming the
/// library item the listen is anchored on — the album, artist or playlist
/// playback started from, or the current track's album when it began anywhere
/// else (Instant Mix, Text to Tunes, a song row, Siri). Another device signed
/// into the same account sees the Now Playing card; tapping it hands the
/// activity here, and the app opens that item rather than just launching.
///
/// Only the identifier travels: the receiving device resolves the item against
/// its own signed-in server, the way every pushed stub does (see
/// ``BaseItemDto/albumNavigationItem``). tvOS has no Handoff, so none of this
/// is compiled there.
enum PlaybackHandoff {
    /// The activity type advertised in `NSUserActivityTypes` and matched by
    /// `onContinueUserActivity`.
    static let activityType = "net.aseriesoftubes.JellyJams.playback"

    private static let itemIDKey = "itemID"
    private static let itemTypeKey = "itemType"
    private static let itemNameKey = "itemName"
    private static let fingerprintKey = "handoverFingerprint"
    private static let instanceKey = "handoverInstance"

    /// The source device's handover identity, carried alongside the anchored
    /// item so a continuation can find the live session on the LAN and adopt
    /// it rather than merely opening the item. Tiny by design — just the
    /// account+server fingerprint and the source's install id, never the
    /// queue.
    struct HandoverPayload: Equatable, Sendable {
        let fingerprint: String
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
    /// is given it rides along, so the continuing device can move the live
    /// session instead of only opening the anchor.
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
            info[fingerprintKey] = handover.fingerprint
            info[instanceKey] = handover.instance
        }
        activity.userInfo = info
    }

    /// The source identity a delivered activity carries, or nil when it predates
    /// handover (or came from a build without it) — the caller then opens the
    /// anchored item the old way.
    static func handoverPayload(from activity: NSUserActivity) -> HandoverPayload? {
        guard let info = activity.userInfo,
              let fingerprint = info[fingerprintKey] as? String, !fingerprint.isEmpty,
              let instance = info[instanceKey] as? String, !instance.isEmpty
        else { return nil }
        return HandoverPayload(fingerprint: fingerprint, instance: instance)
    }

    /// The item a delivered activity names, reconstructed as a pushable stub,
    /// or nil when the payload is missing or unreadable.
    static func target(from activity: NSUserActivity) -> BaseItemDto? {
        guard let info = activity.userInfo,
              let id = info[itemIDKey] as? String, !id.isEmpty,
              let rawType = info[itemTypeKey] as? String,
              let type = ItemType(rawValue: rawType),
              navigableTypes.contains(type)
        else { return nil }
        return BaseItemDto(id: id, name: info[itemNameKey] as? String, type: type)
    }
}
#endif
