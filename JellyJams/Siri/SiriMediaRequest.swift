#if os(iOS) || os(tvOS)
import Foundation
import Intents

/// The contract between the tvOS intent handler and the app's scene for a
/// spoken playback request.
///
/// On tvOS the handle phase answers `.continueInApp` — the tvOS-recommended
/// foreground launch — so the request travels from ``MediaIntentHandler`` to
/// the scene as a user activity, and the scene runs the playback in its own
/// process where the session and player live (see ``SiriPlaybackActivity``).
///
/// The request travels two ways: the system attaches the resolved
/// `INPlayMediaIntent` to the activity's `interaction`, and the handler also
/// copies the resolved identifier, search fields, and playback attributes
/// (shuffle, repeat, queue location) into `userInfo` as a fallback. The
/// snapshot init reads both, preferring the intent.
struct SiriMediaRequest: Sendable {
    /// The activity type SiriKit uses for a `.continueInApp` hand-off: the
    /// intent's own name.
    static let activityType = "INPlayMediaIntent"

    /// userInfo keys carrying the resolved identifier, search fields, and
    /// playback attributes alongside the intent.
    private static let identifierKey = "identifier"
    private static let nameKey = "name"
    private static let artistKey = "artist"
    private static let mediaTypeKey = "mediaType"
    private static let shuffleKey = "shuffle"
    private static let repeatKey = "repeat"
    private static let queueLocationKey = "queueLocation"

    let mediaType: INMediaItemType?
    let name: String?
    let artist: String?
    /// A real library identifier when the request carries one — a resolved
    /// item or a donated interaction, say. Nil for search-bearing requests,
    /// which resolve through the shared pipeline instead.
    let concreteIdentifier: String?
    /// Whether the request asked for shuffled playback ("play X shuffled").
    let shuffleRequested: Bool
    /// Whether the request asked for repeat ("play X on repeat").
    let repeatRequested: Bool
    /// Where in the queue the tracks should land, when the request said.
    let queueLocation: SiriQueueLocation?

    /// Takes a `Sendable` snapshot of the delivered activity, synchronously
    /// on the caller's side, so the intent objects themselves never cross
    /// into the playback task.
    init(activity: NSUserActivity) {
        self.init(intent: activity.interaction?.intent as? INPlayMediaIntent, userInfo: activity.userInfo)
    }

    /// The snapshot's substance, split out from the activity so tests can
    /// hand it an intent directly — `NSUserActivity.interaction` is
    /// read-only, attached by the system at delivery.
    init(intent: INPlayMediaIntent?, userInfo: [AnyHashable: Any]?) {
        let search = intent?.mediaSearch
        name = Self.searchName(from: search) ?? userInfo?[Self.nameKey] as? String
        artist = search?.artistName ?? userInfo?[Self.artistKey] as? String
        if let raw = search?.mediaType.rawValue ?? userInfo?[Self.mediaTypeKey] as? Int {
            mediaType = INMediaItemType(rawValue: raw)
        } else {
            mediaType = nil
        }
        concreteIdentifier = intent?.mediaItems?.first?.identifier ?? userInfo?[Self.identifierKey] as? String
        shuffleRequested = intent?.playShuffled ?? userInfo?[Self.shuffleKey] as? Bool ?? false
        repeatRequested = Self.repeatRequested(from: intent?.playbackRepeatMode)
            ?? userInfo?[Self.repeatKey] as? Bool
            ?? false
        if let intent {
            queueLocation = Self.queueLocation(from: intent.playbackQueueLocation)
        } else if let raw = userInfo?[Self.queueLocationKey] as? Int {
            queueLocation = SiriQueueLocation(rawValue: raw)
        } else {
            queueLocation = nil
        }
    }

    /// The resolved identifier, search fields, and playback attributes as
    /// activity userInfo — the fallback copy of what the intent itself carries.
    static func userInfo(for intent: INPlayMediaIntent) -> [String: Any] {
        var info: [String: Any] = [:]
        if let identifier = intent.mediaItems?.first?.identifier { info[identifierKey] = identifier }
        let search = intent.mediaSearch
        if let name = Self.searchName(from: search) { info[nameKey] = name }
        if let artist = search?.artistName { info[artistKey] = artist }
        if let mediaType = search?.mediaType { info[mediaTypeKey] = mediaType.rawValue }
        if let playShuffled = intent.playShuffled { info[shuffleKey] = playShuffled }
        info[repeatKey] = repeatRequested(from: intent.playbackRepeatMode) ?? false
        if let queueLocation = queueLocation(from: intent.playbackQueueLocation) {
            info[queueLocationKey] = queueLocation.rawValue
        }
        return info
    }

    /// Maps SiriKit's repeat mode onto a boolean: `.all` and `.one` both mean
    /// the user asked for repeat; `.none` and `.unknown` mean they didn't.
    static func repeatRequested(from mode: INPlaybackRepeatMode?) -> Bool? {
        guard let mode else { return nil }
        switch mode {
        case .all, .one: return true
        case .none, .unknown: return false
        @unknown default: return false
        }
    }

    /// Maps SiriKit's queue location onto the shared pipeline's terms:
    /// `.next` plays next, `.later` appends to the tail, and `.now`/`.unknown`
    /// replace the queue (nil).
    static func queueLocation(from location: INPlaybackQueueLocation) -> SiriQueueLocation? {
        switch location {
        case .next: return .next
        case .later: return .tail
        case .now, .unknown: return nil
        @unknown default: return nil
        }
    }

    private static func searchName(from search: INMediaSearch?) -> String? {
        if let mediaName = search?.mediaName, !mediaName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return mediaName
        }
        if search?.mediaType == .album,
           let albumName = search?.albumName,
           !albumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return albumName
        }
        return nil
    }
}
#endif
