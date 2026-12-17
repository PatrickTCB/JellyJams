import Foundation
import JellyfinAPI

extension String {
    /// Jellyfin uses both compact and hyphenated GUIDs across its HTTP and
    /// socket payloads. Keep opaque, non-GUID identifiers intact.
    var jellyfinID: String {
        if utf8.count == 36, let uuid = UUID(uuidString: self) {
            return uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return utf8.count == 32 ? lowercased() : self
    }
}

/// A socket batch, keyed by library item id. `Key` can be a shared metadata
/// key rather than the item's id; prefer the explicit id whenever present.
struct UserDataChanges {
    private(set) var byID: [String: UserItemDataDto] = [:]

    init(_ updates: [UserItemDataDto]) {
        for update in updates {
            let id = (update.itemID.nonEmpty ?? update.key).jellyfinID
            guard !id.isEmpty else { continue }
            byID[id] = update
        }
    }

    var affectsHistory: Bool {
        byID.values.contains { $0.playCount != nil || $0.lastPlayedDate != nil || $0.isPlayed != nil }
    }

    /// Preserve fields absent from a partial notification and the rest of the
    /// item's metadata. Clearing the played flag also clears the history date.
    func updated(_ item: BaseItemDto) -> BaseItemDto? {
        guard let id = item.id, var data = byID[id.jellyfinID] else { return nil }
        if let old = item.userData {
            data.isFavorite = data.isFavorite ?? old.isFavorite
            data.isLikes = data.isLikes ?? old.isLikes
            data.rating = data.rating ?? old.rating
            data.unplayedItemCount = data.unplayedItemCount ?? old.unplayedItemCount
            data.playCount = data.playCount ?? old.playCount
            data.playbackPositionTicks = data.playbackPositionTicks ?? old.playbackPositionTicks
            data.playedPercentage = data.playedPercentage ?? old.playedPercentage
            if data.isPlayed != false { data.lastPlayedDate = data.lastPlayedDate ?? old.lastPlayedDate }
            data.isPlayed = data.isPlayed ?? old.isPlayed
            guard data != old else { return nil }
        }
        var result = item
        result.userData = data
        return result
    }
}
