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
    /// current anchor rather than a stale snapshot.
    static func configure(_ activity: NSUserActivity, target: BaseItemDto?) {
        activity.isEligibleForHandoff = true
        guard let target, let id = target.id, let type = target.itemType else {
            activity.userInfo = [:]
            activity.title = nil
            return
        }
        activity.title = target.displayName
        activity.userInfo = [
            itemIDKey: id,
            itemTypeKey: type.rawValue,
            itemNameKey: target.displayName,
        ]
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
