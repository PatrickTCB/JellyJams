import Foundation

/// The playback the player UI renders and commands: this device's own
/// ``PlayerController``, or a ``RemotePlaybackMonitor`` following another
/// device's session. The views read one surface and never care which it is;
/// `isRemote` marks the controls that only make sense locally (AirPlay
/// routing, the volume slider, seeking) so they can stand down while
/// monitoring.
///
/// Both conformers are `@Observable`, so reading a property through the
/// existential registers observation on the concrete object — the UI tracks
/// whichever surface is active, and re-renders when the router swaps it.
@MainActor
protocol PlaybackSurface: AnyObject {
    var currentItem: BaseItemDto? { get }
    var queue: [QueueEntry] { get }
    var currentIndex: Int? { get }
    var isPlaying: Bool { get }
    var isShuffled: Bool { get }
    var repeatMode: RepeatMode { get }
    /// Whether Infinite Queue keeps this session's queue topped up, or nil
    /// when the session has no switch to show — no backend registered to
    /// extend with. Local it is this device's preference; monitored it is
    /// the source's, as its snapshots publish it.
    var infiniteQueueEnabled: Bool? { get }
    var clock: PlaybackClock { get }
    var canGoNext: Bool { get }
    var canGoPrevious: Bool { get }
    var visibleQueueStartIndex: Int { get }
    var playbackSource: BaseItemDto? { get }
    var errorMessage: String? { get }
    /// Whether this surface is another device's session being monitored.
    var isRemote: Bool { get }

    func togglePlayPause()
    func next()
    func previous()
    /// Starts a whole new listen, replacing the queue. While another device
    /// is being controlled this commands *that* device's player — the app's
    /// play actions all belong to the surface, never to the local player
    /// directly, so a monitored session is not ditched by playing an album.
    func play(_ items: [BaseItemDto], startAt index: Int, shuffled: Bool, source: BaseItemDto?)
    func play(atQueueIndex index: Int)
    func addToQueue(_ items: [BaseItemDto])
    func playNext(_ items: [BaseItemDto])
    func removeFromQueue(atOffsets offsets: IndexSet)
    func clearUpcoming()
    func moveQueue(fromOffsets offsets: IndexSet, toOffset destination: Int)
    func toggleShuffle()
    func cycleRepeatMode()
    func toggleInfiniteQueue()
    func seek(to seconds: Double)
}

extension PlaybackSurface {
    /// The play requirement with the player's own default arguments, so a
    /// call through the surface reads exactly like the local one it replaces:
    /// `surface.play(tracks, source: album)`.
    func play(_ items: [BaseItemDto], startAt index: Int = 0, shuffled: Bool = false, source: BaseItemDto? = nil) {
        play(items, startAt: index, shuffled: shuffled, source: source)
    }
}

extension PlayerController: PlaybackSurface {
    var isRemote: Bool { false }
}

/// Chooses which playback the player UI follows: the remote session being
/// monitored when there is one, else this device's own player. Owned by
/// ``AppServices`` and driven by ``HandoverService``, which sets ``monitor``
/// as sessions are picked up and let go; the views observe the router and
/// read ``surface``.
@MainActor
@Observable
final class PlaybackRouter {
    let player: PlayerController
    var monitor: RemotePlaybackMonitor?

    init(player: PlayerController) {
        self.player = player
    }

    var surface: any PlaybackSurface { monitor ?? player }
}
