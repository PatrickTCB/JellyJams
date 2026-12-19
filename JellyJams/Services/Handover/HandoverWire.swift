import Foundation

/// One queue entry travelling between devices. The entry id is the *source*
/// device's ``QueueEntry/id``, preserved end to end so a later control
/// command can name an entry unambiguously — the same song twice in a queue
/// stays two distinct entries.
struct HandoverQueueEntry: Codable, Sendable, Equatable {
    let entryId: UUID
    let itemId: String
    let mediaSourceID: String?
    let playlistItemID: String?
    let runtimeSeconds: Double?
}

/// The collection a listen started from — the same anchor the persisted
/// playback state and the Handoff activity carry.
struct HandoverSource: Codable, Sendable, Equatable {
    let id: String
    let type: String
    let name: String?
}

/// The full state of one device's listen, as the handover API publishes it.
/// `GET /session` answers it with the ticking clock position; `POST
/// /takeover` answers it with the exact `AVPlayer` position at the moment
/// the source paused.
///
/// Only identifiers travel: the receiving device resolves the items against
/// its own signed-in server, the way queue restore does. `positionAsOf`
/// (epoch seconds) lets a monitor extrapolate the position between polls
/// while `isPlaying` — the same trick the lock screen uses.
struct HandoverSnapshot: Codable, Sendable, Equatable {
    var v: Int = HandoverIdentity.protocolVersion
    var deviceName: String
    var deviceClass: String
    /// Bumped by the source on every state change (track, transport, queue,
    /// modes) so a monitor can tell something happened between polls.
    var seq: Int = 0
    var queue: [HandoverQueueEntry]
    var currentIndex: Int?
    var currentTime: Double
    var positionAsOf: Double
    var isPlaying: Bool
    var duration: Double
    var isShuffled: Bool
    var repeatMode: RepeatMode
    /// The source's Infinite Queue switch, so a monitoring device can show
    /// and toggle it. Nil when there is nothing to switch — no backend
    /// registered to extend the queue with — which an older source's answer
    /// also reads as, standing the button down rather than misreporting it.
    var infiniteQueueEnabled: Bool? = nil
    var playSessionId: String
    /// The source listen's identity — stable across its track advances and
    /// queue edits, and adopted unchanged by a takeover, so the listen keeps
    /// its identity as it moves between devices. Nil from a source built
    /// before listens had identities; additive, so no protocol version bump.
    var listenId: UUID? = nil
    var source: HandoverSource?
    /// The current track's title and artist, for the handover menu's
    /// preview line. Never TXT, which the whole LAN can read: while the
    /// source keeps control to its own account these answer authenticated
    /// same-user peers only; a source that has opened control to the network
    /// answers any peer.
    var currentTitle: String?
    var currentArtist: String?
}

/// A remote-control command: `POST /control`. The source applies it to its
/// own player exactly as a local tap would. Queue edits name entries by the
/// source's ``QueueEntry/id`` (carried in the snapshot), so the same song
/// twice stays two distinct targets; appends and new listens (`playItems`)
/// name items by server id, which the source resolves against its own server.
struct HandoverControl: Codable, Sendable, Equatable {
    enum Action: String, Codable, Sendable {
        case togglePlayPause, play, pause, next, previous
        case toggleShuffle, cycleRepeat, toggleInfiniteQueue
        case addToQueue, playNext, removeFromQueue, playAt, clearUpcoming
        case moveQueue
        case playItems
    }

    let action: Action
    /// For `addToQueue` / `playNext` / `playItems`: server item ids, in order.
    var itemIds: [String]?
    /// For `removeFromQueue`: the source entry ids to remove.
    /// For `moveQueue`: the source entry ids to move, in queue order.
    var entryIds: [UUID]?
    /// For `playAt`: the source entry id to jump to.
    var entryId: UUID?
    /// For `moveQueue`: the source entry id the moved block lands in front
    /// of — nil when the block moves to the end of the queue. Naming the
    /// anchor rather than an offset keeps the move meaningful even when the
    /// source's queue has changed since the snapshot the drag came from.
    var destinationEntryId: UUID?
    /// For `playItems`: the position in `itemIds` the listen starts from.
    var startIndex: Int?
    /// For `playItems`: whether the new queue starts shuffled.
    var shuffled: Bool?
    /// For `playItems`: the collection the listen started from — the same
    /// anchor a local play carries, so the source's player keeps it.
    var source: HandoverSource?
}
