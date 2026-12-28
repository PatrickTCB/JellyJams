import Foundation
import AVFoundation
import Observation
import OSLog
#if os(iOS)
import UIKit
#endif

private let playbackLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "net.aseriesoftubes.JellyJams",
    category: "Playback"
)

struct QueueEntry: Identifiable, Sendable {
    let id: UUID
    let item: BaseItemDto

    /// - Parameter id: an existing entry identity to keep — a queue adopted
    ///   from another device keeps that device's entry ids, so control
    ///   commands naming an entry mean the same thing on both sides.
    init(id: UUID = UUID(), item: BaseItemDto) {
        self.id = id
        self.item = item
    }
}

private struct PersistedQueueEntry: Codable, Sendable {
    let id: UUID
    let itemId: String
    let mediaSourceID: String?
    let playlistItemID: String?
    let runtimeSeconds: Double?
}

private struct PersistedSource: Codable, Sendable {
    let id: String
    let type: String
    let name: String?
}

private struct PlaybackState: Codable, Sendable {
    let queue: [PersistedQueueEntry]
    let currentIndex: Int?
    let currentTime: Double
    let isShuffled: Bool
    let repeatMode: RepeatMode
    let playSessionId: String
    /// Optional: a state saved before listens had identities decodes without
    /// one, and the restored listen simply starts a fresh id.
    let listenId: UUID?
    let source: PersistedSource?
}

extension PlaybackState {
    /// A handover snapshot in the persisted shape the rehydrator reads —
    /// a takeover reuses the whole restore path.
    init(_ snapshot: HandoverSnapshot) {
        self.init(
            queue: snapshot.queue.map {
                PersistedQueueEntry(
                    id: $0.entryId,
                    itemId: $0.itemId,
                    mediaSourceID: $0.mediaSourceID,
                    playlistItemID: $0.playlistItemID,
                    runtimeSeconds: $0.runtimeSeconds
                )
            },
            currentIndex: snapshot.currentIndex,
            currentTime: snapshot.currentTime,
            isShuffled: snapshot.isShuffled,
            repeatMode: snapshot.repeatMode,
            playSessionId: snapshot.playSessionId,
            listenId: snapshot.listenId,
            source: snapshot.source.map { PersistedSource(id: $0.id, type: $0.type, name: $0.name) }
        )
    }
}

/// The ticking transport position: playback time and total length.
///
/// Its own observable object, separate from ``PlayerController``: these
/// values change every half second while playing, and only the scrubber and
/// now-playing UI observe them. The split began as a workaround for
/// `ObservableObject`, whose whole-object invalidation re-rendered every view
/// observing the queue on each tick; Observation tracks each property on its
/// own, so the split is organisation now rather than a performance need.
/// Writes belong to ``PlayerController``.
@MainActor
@Observable
final class PlaybackClock {
    var currentTime: Double = 0
    var duration: Double = 0
}

/// Owns audio playback: the queue, the `AVPlayer`, transport controls, shuffle
/// and repeat, system Now Playing integration, and server playback reporting.
@MainActor
@Observable
final class PlayerController {
    /// The transport position, kept on an object of its own; see
    /// ``PlaybackClock``.
    let clock = PlaybackClock()
    private(set) var queue: [QueueEntry] = []
    private(set) var currentIndex: Int?
    private(set) var isPlaying = false
    private(set) var isShuffled = false
    private(set) var errorMessage: String?
    /// Policy failures cannot be resolved by retrying the same request.
    private(set) var canRetryPlayback = true
    var repeatMode: RepeatMode = .repeatNone {
        didSet {
            updateNowPlaying()
            if repeatMode != oldValue {
                savePlaybackState()
            }
        }
    }
    #if os(macOS)
    /// The app's playback volume, from 0 to 1, remembered across launches.
    /// iOS and tvOS have no in-app volume: the hardware/remote and system
    /// controls own it.
    var volume: Float = PlayerController.storedVolume {
        didSet {
            let clamped = min(max(volume, 0), 1)
            if clamped != volume { volume = clamped; return }
            applyNormalizationGain()
            UserDefaults.standard.set(volume, forKey: Self.volumeKey)
        }
    }
    private static let volumeKey = "jellyjams.volume"
    private static var storedVolume: Float {
        guard UserDefaults.standard.object(forKey: volumeKey) != nil else { return 1 }
        return min(max(UserDefaults.standard.float(forKey: volumeKey), 0), 1)
    }
    #endif

    /// The current track's loudness normalization, in dB — the server's gain
    /// for the track or its album, or none when the normalization feature is
    /// off or the item carries no gain. Applied on top of the player's volume
    /// so the user's own volume control keeps full say over the final level;
    /// `0` is no normalization, which is also the neutral multiplier.
    @ObservationIgnored private var normalizationGain: Double = 0 {
        didSet { applyNormalizationGain() }
    }

    /// The linear multiplier a loudness normalization gain, in dB, calls for:
    /// the neutral `1` when there is none, `10^(gain/20)` otherwise — a gain
    /// of `+6` dB doubles the level, `-6` halves it. Pure so the server-reported
    /// gain can be unit-tested without an `AVPlayer` in the middle of the math.
    nonisolated static func normalizationMultiplier(forGain dB: Double) -> Double {
        dB == 0 ? 1 : pow(10, dB / 20)
    }

    /// Pushes the user's volume times the current track's normalization into
    /// the player, so a track change and a volume change apply the same math.
    private func applyNormalizationGain() {
        let multiplier = Self.normalizationMultiplier(forGain: normalizationGain)
        #if os(macOS)
        let userVolume = min(max(volume, 0), 1)
        player.volume = userVolume * Float(multiplier)
        #else
        player.volume = Float(multiplier)
        #endif
    }

    private let player = AVPlayer()
    @ObservationIgnored private var client: JellyfinService?
    @ObservationIgnored private var isServerUnavailable = false
    @ObservationIgnored private var streamIsParked = false
    @ObservationIgnored private weak var downloads: DownloadStore?
    @ObservationIgnored private weak var preferences: PreferencesStore?
    /// Follow the preferences the player acts on as they change. Replaced on
    /// every ``configure(preferences:)``, and cancelled with the player.
    @ObservationIgnored private var infiniteQueueObservation: Task<Void, Never>?
    @ObservationIgnored private var normalizationObservation: Task<Void, Never>?
    /// The Infinite Queue fetcher, configured from ``AppServices`` as the
    /// session and backend settings describe. Nil — or unconfigured — while
    /// there is no backend account to extend a queue with.
    @ObservationIgnored private var queueExtender: QueueExtender?

    /// The user's favourite overrides, so the Now Playing transport — the
    /// lock screen heart — can flip the current track's favourite state exactly
    /// like an in-app tap does.
    @ObservationIgnored private var favourites: FavouriteStore?
    @ObservationIgnored private var favouritesObservation: Task<Void, Never>?
    /// The player's last observed time-control status. A change — starting,
    /// pausing, stalling to buffer, recovering — is one of the moments the
    /// lock screen's elapsed time is re-sent, since the system extrapolates
    /// it from the last update.
    @ObservationIgnored private var lastTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    /// Replaced whenever the queue is swapped wholesale or deliberately cut
    /// short, so an extension fetched for an older queue can never land in
    /// the new one — the same guard ``BanStore`` keeps over its ban lists.
    @ObservationIgnored private var queueGeneration = UUID()
    /// Whether an extension request is in flight. Extension checks run on
    /// every queue event, which arrive far faster than the backend answers;
    /// without this, one slow fetch would stack identical ones behind it.
    @ObservationIgnored private var isExtendingQueue = false
    /// The generation of a listen Clear Upcoming cut short. The listener
    /// ended it on purpose, so Infinite Queue leaves it alone until they
    /// lengthen it again: adding tracks, flipping the switch, or starting a
    /// new listen — which comes with a generation of its own.
    @ObservationIgnored private var heldQueueGeneration: UUID?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var originalQueue: [QueueEntry]?
    /// The identity of this *listen*, as distinct from ``playSessionId``:
    /// one id from the moment a queue is started until it is replaced, stable
    /// across track advances, queue edits, pause and resume — and across this
    /// app's own relaunch, since the persisted state and a handover snapshot
    /// both carry it. It is what the handover advertisement publishes as
    /// `sid`, so a controller that remembers "session x on device y" can tell
    /// at a glance whether the listen it followed is still going. A per-track
    /// play session id could not answer that: the source advances tracks
    /// while the controller is away.
    private(set) var listenId = UUID()
    @ObservationIgnored private var playSessionId = UUID().uuidString
    @ObservationIgnored private var playingMediaSourceID: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lastProgressReport = Date.distantPast
    #if os(iOS)
    /// When the playback state was last persisted, so the half-second time
    /// observer writes a fresh resume point roughly every two seconds while
    /// audio is playing without hammering `UserDefaults` on every tick.
    @ObservationIgnored private var lastStateSave = Date.distantPast
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?
    private static let stateSaveInterval: TimeInterval = 2
    #endif
    @ObservationIgnored private var hasActivePlayback = false
    @ObservationIgnored private var reportingTask: Task<Void, Never>?
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var failedToEndObserver: NSObjectProtocol?
    /// Whether the user has asked for playback, as distinct from whether the
    /// `AVPlayer` is producing sound right now.
    ///
    /// ``isPlaying`` tracks the player, so it drops to false on its own when
    /// the system pauses us for an interruption — and the periodic time
    /// observer can write that before the interruption notification is even
    /// delivered. This flag only moves when something *asks* for a state
    /// change, which is what "was it playing before the call?" has to mean.
    @ObservationIgnored private var isPlaybackRequested = false
    #if os(iOS) || os(tvOS)
    @ObservationIgnored private var sessionInactiveObserver: NSObjectProtocol?
    @ObservationIgnored private var resumptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    /// Whether this app currently holds the audio session. Claiming it is what
    /// silences whatever else is playing, so it is tracked rather than
    /// re-requested on every transport action.
    @ObservationIgnored private var isAudioSessionActive = false
    /// Whether playback was running when an interruption began, so it is only
    /// resumed if it was actually interrupted.
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    #endif

    var currentItem: BaseItemDto? {
        guard let index = currentIndex, queue.indices.contains(index) else { return nil }
        return queue[index].item
    }

    var hasQueue: Bool { !queue.isEmpty }

    /// The library item — album, artist or playlist — playback was started
    /// from, when the caller named one. Nil for a listen that began anywhere
    /// else (a song row, Instant Mix, Text to Tunes, Siri), which the Handoff
    /// activity then anchors on the current track's album instead.
    private(set) var playbackSource: BaseItemDto?

    #if !os(tvOS)
    /// The library anchor published with Handoff (for the card title and older
    /// receivers): the collection playback started from when it is one the
    /// library can open, else the current track's album. Nil when nothing is
    /// loaded or the current track has no navigable source or album.
    var handoffTarget: BaseItemDto? {
        PlaybackHandoff.target(source: playbackSource, currentItem: currentItem)
    }
    #endif

    /// Whether the track currently playing is favourited, resolved through the
    /// store so a session override beats the server snapshot.
    var isCurrentItemFavourite: Bool {
        guard let item = currentItem, let favourites else { return false }
        return favourites.isFavourite(item)
    }

    /// How many already-played tracks the queue UI keeps visible above the
    /// current one.
    static let visibleHistoryCount = 2

    /// The first queue index the queue UI shows. Older played entries stay in
    /// ``queue`` — so Previous and Repeat All still reach them — but are hidden.
    var visibleQueueStartIndex: Int {
        guard let index = currentIndex, queue.indices.contains(index) else { return 0 }
        return max(0, index - Self.visibleHistoryCount)
    }

    var canGoNext: Bool {
        guard let index = currentIndex else { return false }
        return index + 1 < queue.count || (repeatMode == .repeatAll && !queue.isEmpty)
    }

    var canGoPrevious: Bool { currentIndex != nil }

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = true
        #if os(tvOS)
        // Let the system screen saver start while music plays, after the
        // idle time the listener chose in Settings — the Music app's
        // behaviour. AVPlayer holds the idle timer off by default while it
        // plays, audio-only included; this opts out, handing the screen back
        // to the system. Playback continues under the screen saver through
        // the `audio` background mode and the non-mixable session (see
        // ``prepareAudioSession()``). Set once, at creation: tvOS 26 has
        // been reported to ignore later flips back to true, so the lyrics
        // sheet keeps the screen on via the idle timer instead (see
        // ``LyricsView``).
        player.preventsDisplaySleepDuringVideoPlayback = false
        #endif
        #if os(macOS)
        player.volume = volume
        #endif
        setupTimeObserver()
        setupEndObserver()
        setupFailureObserver()
        prepareAudioSession()
        setupAudioSessionObservers()
        setupBackgroundObserver()
        NowPlayingCenter.shared.configure(RemoteCommandHandlers(
            play: { [weak self] in self?.resume() },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.togglePlayPause() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] time in self?.seek(to: time) },
            like: { [weak self] in self?.toggleFavourite() },
            shuffle: { [weak self] enabled in self?.setShuffle(enabled) },
            repeatMode: { [weak self] mode in self?.repeatMode = mode }
        ))
    }

    func configure(client: JellyfinService?) {
        if client?.policy.isBrowseOnly == true { clearQueue() }
        self.client = client
    }

    /// Jellyfin announced an interruption. A local file can keep playing. If
    /// the current stream has since been downloaded, move to that copy at the
    /// same position. Otherwise park the listen until the user resumes it.
    func setServerUnavailable(_ unavailable: Bool) {
        guard unavailable != isServerUnavailable else { return }
        isServerUnavailable = unavailable
        if !unavailable {
            if isPlaying && !hasActivePlayback { reportStart() }
            return
        }
        guard let index = currentIndex, let item = currentItem,
              let asset = player.currentItem?.asset as? AVURLAsset, !asset.url.isFileURL else { return }

        let position = preciseCurrentTime()
        if client?.policy.canDownload == true, let id = item.id, downloads?.localURL(forItemId: id) != nil {
            startPlayback(at: index, resuming: isPlaybackRequested)
            seek(to: position)
            return
        }
        parkStream(at: position)
    }

    /// The server notice already explains the pause. Keep the track ready
    /// for Play without presenting a second, speculative playback error.
    private func parkStream(at position: Double) {
        streamIsParked = true
        clock.currentTime = position
        hasActivePlayback = false
        itemStatusObserver?.invalidate()
        errorMessage = nil
        pause()
        player.replaceCurrentItem(with: nil)
    }

    func configure(downloads: DownloadStore?) {
        self.downloads = downloads
    }

    func configure(preferences: PreferencesStore?) {
        self.preferences = preferences
        // Turning Infinite Queue on mid-listen should top the queue up right
        // away, not at the next track change — a listener sitting on the last
        // track would otherwise watch the toggle do nothing. A change arrives
        // once it has landed, so the check reads the fresh choice.
        // `dropFirst()` skips the value observation starts from: wiring is
        // not a request to extend.
        infiniteQueueObservation?.cancel()
        infiniteQueueObservation = Task { [weak self] in
            for await _ in Observations({ preferences?.infiniteQueueEnabled }).dropFirst() {
                guard let self else { return }
                // Flipping the switch asks afresh, even of a listen Clear
                // Upcoming cut short.
                heldQueueGeneration = nil
                maybeExtendQueue()
            }
        }
        normalizationObservation?.cancel()
        normalizationObservation = Task { [weak self] in
            for await enabled in Observations({ preferences?.audioNormalizationEnabled }).dropFirst() {
                guard let self else { return }
                normalizationGain = enabled == true
                    ? currentItem?.loudnessNormalizationGain ?? 0
                    : 0
            }
        }
    }

    func configure(queueExtender: QueueExtender?) {
        self.queueExtender = queueExtender
    }

    func configure(favourites: FavouriteStore?) {
        self.favourites = favourites
        favouritesObservation?.cancel()
        favouritesObservation = nil
        guard favourites != nil else { return }
        // The lock screen heart follows the current track's favourite state,
        // changed anywhere in the app while the track plays. `dropFirst()`
        // skips the value observation starts from: wiring changes no heart.
        favouritesObservation = Task { [weak self] in
            let favouriteStates = Observations { [weak self] in self?.isCurrentItemFavourite ?? false }
            for await isFavourite in favouriteStates.dropFirst() {
                guard let self else { return }
                guard currentItem != nil else { continue }
                NowPlayingCenter.shared.updateFavourite(isFavourite)
            }
        }
    }

    // MARK: - State Persistence

    private let playbackStateKey = "jellyjams.playbackState"

    /// Forgets what the player persists — the resume point on iOS, the
    /// remembered volume on macOS — returning both to what a fresh install
    /// reads. The queue itself is ``clearQueue()``'s business, which the
    /// sign-out wiring runs alongside this.
    func forgetEverything() {
        clearSavedPlaybackState()
        #if os(macOS)
        volume = 1
        #endif
    }

    private func clearSavedPlaybackState() {
        defaults.removeObject(forKey: playbackStateKey)
        #if os(iOS)
        lastStateSave = .distantPast
        #endif
    }

    func savePlaybackState() {
        #if os(iOS)
        guard hasQueue else { return }
        let persistedQueue = queue.map { entry in
            PersistedQueueEntry(
                id: entry.id,
                itemId: entry.item.id ?? "",
                mediaSourceID: entry.item.mediaSourceID,
                playlistItemID: entry.item.playlistItemID,
                runtimeSeconds: entry.item.runtimeSeconds
            )
        }
        let state = PlaybackState(
            queue: persistedQueue,
            currentIndex: currentIndex,
            currentTime: clock.currentTime,
            isShuffled: isShuffled,
            repeatMode: repeatMode,
            playSessionId: playSessionId,
            listenId: listenId,
            source: playbackSource.flatMap { item in
                guard let id = item.id, let type = item.itemType else { return nil }
                return PersistedSource(id: id, type: type.rawValue, name: item.name)
            }
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: playbackStateKey)
            lastStateSave = now()
        }
        #endif
    }

    func savePlaybackStateIfDue() {
        #if os(iOS)
        guard isPlaying, hasQueue else { return }
        guard now().timeIntervalSince(lastStateSave) >= Self.stateSaveInterval else { return }
        savePlaybackState()
        #endif
    }

    func restorePlaybackState() {
        #if os(iOS)
        guard let client, !client.policy.isBrowseOnly, let data = defaults.data(forKey: playbackStateKey) else { return }
        guard let state = try? JSONDecoder().decode(PlaybackState.self, from: data) else {
            clearSavedPlaybackState()
            return
        }
        guard !state.queue.isEmpty else { return }

        Task {
            _ = await rehydrateQueue(from: state, client: client)
        }
        #endif
    }

    /// Rebuilds a queue from saved identifiers and resumes it. Two callers:
    /// launch restore (the persisted state, which must never replace a queue
    /// the user already started) and handover takeover (`replacing: true`,
    /// where adopting the other device's listen is the whole point).
    ///
    /// Answers whether the saved queue landed. False when not one of its
    /// tracks resolved — the player is left exactly as it was — or when a
    /// launch restore found a newer queue already in its place.
    private func rehydrateQueue(
        from state: PlaybackState,
        client: JellyfinService,
        replacing: Bool = false
    ) async -> Bool {
        guard !client.policy.isBrowseOnly else { return false }
        let savedIDs = state.queue.map(\.itemId)
        var seen = Set<String>()
        let uniqueIDs = savedIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        var itemsByID: [String: BaseItemDto] = [:]
        do {
            // One batched lookup rather than a request per track. An id the
            // server no longer knows is simply absent from the answer.
            for item in try await client.tracks(byIds: uniqueIDs) {
                if let id = item.id { itemsByID[id] = item }
            }
        } catch {
            // No server: whatever was downloaded can still be restored, from
            // the snapshot saved with its file.
            playbackLogger.debug("Could not fetch the saved queue: \(error.localizedDescription, privacy: .public)")
            guard client.policy.canDownload else { return false }
            for id in uniqueIDs {
                if let track = downloads?.downloadedTrack(id: id) { itemsByID[id] = track }
            }
        }

        // A queue that appeared while the saved state was being fetched belongs
        // to something newer — playback the user started before the fetch
        // completed, or playback an App Intent began in the background. The
        // stale saved queue must not replace it, nor disturb the newer queue's
        // saved state. A takeover, by contrast, is a deliberate replacement of
        // whatever is queued.
        guard self.client === client else { return false }
        if !replacing {
            guard queue.isEmpty else {
                return false
            }
        }

        let restored = Self.restoredQueue(savedIDs, currentIndex: state.currentIndex, resolving: itemsByID)
        guard !restored.items.isEmpty else {
            if !replacing { clearSavedPlaybackState() }
            return false
        }
        
        // In case a queue is being replaced, it should report back to Jellyfin
        // that the current listening session has stopped
        if replacing {
            reportStopped()
        }
        
        // The restored items follow the saved order with unresolved entries
        // dropped, so they zip one-to-one against the saved entries that
        // resolved — keeping each entry's identity. A takeover depends on
        // it: the source device's entry ids are what its control commands
        // name.
        let resolvedSaved = state.queue.filter { itemsByID[$0.itemId] != nil }
        let entries = zip(restored.items, resolvedSaved).map { item, saved in
            QueueEntry(id: saved.id, item: item)
        }
        // A restored queue is a fresh queue: any extension in flight when
        // the app went away belongs to a listen that no longer exists.
        queueGeneration = UUID()
        queue = entries
        isShuffled = state.isShuffled
        playSessionId = state.playSessionId
        // Have to set the original queue to nil, as there's no way
        // to know what it is.
        originalQueue = nil
        // The listen keeps its identity across a restore — a controller
        // remembering this device's session still finds it after a relaunch.
        // A takeover carries the source's id the same way; a state saved
        // before listens had identities starts a fresh one.
        listenId = state.listenId ?? UUID()
        playbackSource = state.source.flatMap { saved in
            ItemType(rawValue: saved.type).map { BaseItemDto(id: saved.id, name: saved.name, type: $0) }
        }
        repeatMode = state.repeatMode

        if let index = restored.currentIndex {
            // The saved position belongs to the saved track; a stand-in
            // starts from the top.
            let resumeTime = restored.resumesSavedTrack ? state.currentTime : 0
            currentIndex = index
            clock.currentTime = resumeTime
            startPlayback(at: index, reportingPreviousItem: false, resuming: false)
            guard player.currentItem != nil else { return false }
            if resumeTime > 0 {
                seek(to: resumeTime)
            }
        } else {
            savePlaybackState()
        }

        return true
    }

    /// What a saved queue restores to: the saved tracks the lookup could
    /// resolve, in their saved order, and where in that list to resume.
    ///
    /// The saved index points into the *saved* list, so it is mapped onto the
    /// restored one — applied as-is after earlier tracks dropped out, it
    /// resumed a different song. When the saved track itself is gone, the
    /// next surviving track stands in (the last one, if none follow), and
    /// `resumesSavedTrack` is false so it starts from the top.
    nonisolated static func restoredQueue(
        _ savedIDs: [String],
        currentIndex: Int?,
        resolving itemsByID: [String: BaseItemDto]
    ) -> (items: [BaseItemDto], currentIndex: Int?, resumesSavedTrack: Bool) {
        var items: [BaseItemDto] = []
        var restoredIndex: Int?
        var resumesSavedTrack = false
        for (position, id) in savedIDs.enumerated() {
            guard let item = itemsByID[id] else { continue }
            if let currentIndex, restoredIndex == nil, position >= currentIndex {
                restoredIndex = items.count
                resumesSavedTrack = position == currentIndex
            }
            items.append(item)
        }
        if currentIndex != nil, restoredIndex == nil, !items.isEmpty {
            restoredIndex = items.count - 1
        }
        return (items, restoredIndex, resumesSavedTrack)
    }

    // MARK: - Handover

    /// This listen as a wire snapshot another device can monitor or adopt.
    /// Only identifiers travel; the receiver resolves items against its own
    /// signed-in server. `precise` reads the playhead straight from the
    /// `AVPlayer` — the position a takeover resumes from — rather than the
    /// half-second ticking clock a monitor extrapolates between polls.
    func handoverSnapshot(precise: Bool = false) -> HandoverSnapshot? {
        guard currentItem != nil else { return nil }
        let position = precise ? preciseCurrentTime() : clock.currentTime
        return HandoverSnapshot(
            deviceName: HandoverIdentity.deviceName,
            deviceClass: HandoverIdentity.deviceClass,
            queue: queue.map { entry in
                HandoverQueueEntry(
                    entryId: entry.id,
                    itemId: entry.item.id ?? "",
                    mediaSourceID: entry.item.mediaSourceID,
                    playlistItemID: entry.item.playlistItemID,
                    runtimeSeconds: entry.item.runtimeSeconds
                )
            },
            currentIndex: currentIndex,
            currentTime: position,
            positionAsOf: Date().timeIntervalSince1970,
            isPlaying: isPlaying,
            duration: clock.duration,
            isShuffled: isShuffled,
            repeatMode: repeatMode,
            infiniteQueueEnabled: infiniteQueueEnabled,
            playSessionId: playSessionId,
            listenId: listenId,
            source: playbackSource.flatMap { item in
                guard let id = item.id, let type = item.itemType else { return nil }
                return HandoverSource(id: id, type: type.rawValue, name: item.name)
            },
            currentTitle: currentItem?.displayName,
            currentArtist: currentItem?.subtitleArtist
        )
    }

    private func preciseCurrentTime() -> Double {
        if streamIsParked { return clock.currentTime }
        let seconds = CMTimeGetSeconds(player.currentTime())
        return seconds.isFinite ? seconds : clock.currentTime
    }

    /// Hands this listen to another device: answers the exact position,
    /// pauses, and reports the stop so the server's resume point is the
    /// handover point. The queue stays — the source is merely paused, and
    /// remains a local session of its own.
    func handoverTakeoverSnapshot() -> HandoverSnapshot? {
        guard let snapshot = handoverSnapshot(precise: true) else { return nil }
        clock.currentTime = snapshot.currentTime
        pause()
        reportStopped()
        return snapshot
    }

    /// Adopts a listen handed over from another device, replacing whatever
    /// is queued — the same replacement semantics as playing another album.
    /// Plays when the source was playing; stays paused at the handover
    /// position when it was not. Answers whether the listen landed: when
    /// none of the snapshot's tracks resolve here, the player is left as it
    /// was — resuming would start whatever was already loaded, not the
    /// listen handed over — and the source, paused for the handover, is the
    /// caller's to put back. Async so the caller can hold off its own
    /// session bookkeeping until the adopted queue has actually landed.
    func takeOver(_ snapshot: HandoverSnapshot) async -> Bool {
        guard let client else { return false }
        let state = PlaybackState(snapshot)
        guard await rehydrateQueue(from: state, client: client, replacing: true) else { return false }
        if snapshot.isPlaying { resume() }
        return true
    }

    /// Ditches the local listen for a remote one being monitored: a stop
    /// report at the current position, an empty queue, and no persisted
    /// resume point to resurrect it on the next launch.
    func abandonForMonitoring() {
        clearQueue()
    }

    /// Tears down the observers that keep the `AVPlayer` (and this controller)
    /// alive. Without this, every discarded controller leaves a periodic time
    /// observer running and several notification registrations behind — and
    /// the tasks following its preferences and favourites waiting on changes
    /// that no longer concern it.
    isolated deinit {
        infiniteQueueObservation?.cancel()
        normalizationObservation?.cancel()
        favouritesObservation?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failedToEndObserver { NotificationCenter.default.removeObserver(failedToEndObserver) }
        #if os(iOS) || os(tvOS)
        if let sessionInactiveObserver { NotificationCenter.default.removeObserver(sessionInactiveObserver) }
        if let resumptionObserver { NotificationCenter.default.removeObserver(resumptionObserver) }
        if let routeChangeObserver { NotificationCenter.default.removeObserver(routeChangeObserver) }
        #endif
        #if os(iOS)
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        #endif
        itemStatusObserver?.invalidate()
    }

    // MARK: - Transport

    func play(_ items: [BaseItemDto], startAt index: Int = 0, shuffled: Bool = false, source: BaseItemDto? = nil) {
        guard client?.policy.isBrowseOnly != true else { return }
        let indexedAudioItems = items.enumerated().filter {
            $0.element.itemType == .audio || $0.element.itemType == nil
        }
        let audioItems = indexedAudioItems.map(\.element)
        guard !audioItems.isEmpty else { return }
        reportStopped()
        // A whole new queue retires any extension still in flight for the
        // old one.
        queueGeneration = UUID()
        // A new listen is a new session: the id controllers remember no
        // longer names what this device is playing.
        listenId = UUID()
        playbackSource = source
        let entries = audioItems.map { QueueEntry(item: $0) }
        originalQueue = nil
        if shuffled {
            var shuffledEntries = entries
            shuffledEntries.shuffle()
            originalQueue = entries
            queue = shuffledEntries
            isShuffled = true
            startPlayback(at: 0, reportingPreviousItem: false)
        } else {
            queue = entries
            isShuffled = false
            let requestedIndex = indexedAudioItems.firstIndex { $0.offset == index } ?? 0
            startPlayback(at: requestedIndex, reportingPreviousItem: false)
        }
    }

    func playNext(_ item: BaseItemDto) {
        playNext([item])
    }

    /// Inserts a whole collection directly after the current track, preserving
    /// its order. Starts playback instead when nothing is queued yet.
    func playNext(_ items: [BaseItemDto]) {
        guard client?.policy.isBrowseOnly != true else { return }
        let audioItems = items.filter { $0.itemType == .audio || $0.itemType == nil }
        guard !audioItems.isEmpty else { return }
        guard let index = currentIndex, queue.indices.contains(index) else {
            play(audioItems)
            return
        }
        let entries = audioItems.map { QueueEntry(item: $0) }
        let currentEntryID = queue[index].id
        queue.insert(contentsOf: entries, at: index + 1)
        if isShuffled {
            if let originalIndex = originalQueue?.firstIndex(where: { $0.id == currentEntryID }) {
                originalQueue?.insert(contentsOf: entries, at: originalIndex + 1)
            } else {
                originalQueue?.append(contentsOf: entries)
            }
        }
        // A track now follows the current one, so the system's Next comes alive.
        updateNowPlaying()
        savePlaybackState()
        // The listener lengthening the listen hands it back to Infinite Queue.
        heldQueueGeneration = nil
        maybeExtendQueue()
    }

    func addToQueue(_ items: [BaseItemDto]) {
        guard client?.policy.isBrowseOnly != true else { return }
        let audioItems = items.filter { $0.itemType == .audio || $0.itemType == nil }
        if queue.isEmpty {
            play(audioItems)
        } else {
            guard !audioItems.isEmpty else { return }
            let entries = audioItems.map { QueueEntry(item: $0) }
            queue.append(contentsOf: entries)
            heldQueueGeneration = nil
            if isShuffled {
                originalQueue?.append(contentsOf: entries)
            }
            updateNowPlaying()
            savePlaybackState()
        }
    }

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    /// The lock screen / Control Centre heart: flips the current track's
    /// favourite state through the store, which persists to the server like
    /// any other favourite write, then refreshes the now playing state so the
    /// heart reflects the new favourite.
    func toggleFavourite() {
        guard let item = currentItem else { return }
        favourites?.toggle(item)
        updateNowPlaying()
    }

    /// The queue for a Siri "play something" request with nothing specific
    /// named: favourite songs in a random order, falling back to a random
    /// sample of all songs when nothing is favourited. The order comes from
    /// the server (`sortBy: .random`), so it is played as delivered.
    nonisolated static func fallbackQueue(client: JellyfinService) async throws -> [BaseItemDto] {
        let favourites = try await client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            sortBy: .random,
            filters: [.isFavorite],
            limit: fallbackQueueLimit
        ).items ?? []
        if !favourites.isEmpty { return favourites }
        return try await client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            sortBy: .random,
            limit: fallbackQueueLimit
        ).items ?? []
    }

    /// How many songs a server-side shuffle asks for — the same sample size
    /// the Jellyfin web client's shuffle uses.
    private static let fallbackQueueLimit = 300

    func resume() {
        guard client?.policy.isBrowseOnly != true, let currentItem else { return }
        if streamIsParked, let index = currentIndex {
            guard !isServerUnavailable || downloads?.isDownloaded(currentItem) == true else { return }
            let position = clock.currentTime
            startPlayback(at: index, reportingPreviousItem: false)
            if player.currentItem != nil { seek(to: position) }
            return
        }
        guard let item = player.currentItem, item.status != .failed else { return }
        startPlayer()
        isPlaying = true
        updateNowPlaying()
        if hasActivePlayback {
            reportProgress(force: true)
        } else {
            reportStart()
        }
    }

    func pause() {
        isPlaybackRequested = false
        player.pause()
        isPlaying = false
        updateNowPlaying()
        reportProgress(force: true)
        savePlaybackState()
    }

    func next() {
        guard let index = currentIndex else { return }
        if index + 1 < queue.count {
            playbackLogger.debug("Advancing from queue index \(index) to \(index + 1)")
            startPlayback(at: index + 1)
        } else if repeatMode == .repeatAll, !queue.isEmpty {
            playbackLogger.debug("Wrapping from queue index \(index) back to 0 (Repeat All)")
            startPlayback(at: 0)
        } else {
            playbackLogger.info("Reached the end of the queue")
            finishPlayback()
        }
    }

    func previous() {
        guard let index = currentIndex else { return }
        if clock.currentTime > 3 {
            seek(to: 0)
        } else if index > 0 {
            startPlayback(at: index - 1)
        } else {
            seek(to: 0)
        }
    }

    func play(atQueueIndex index: Int) {
        guard queue.indices.contains(index) else { return }
        startPlayback(at: index)
    }

    /// Rebuilds and replays the current track. A failed `AVPlayerItem` is
    /// terminal, so recovering means creating a fresh item, not calling `play()`.
    func retry() {
        guard let index = currentIndex else { return }
        startPlayback(at: index, reportingPreviousItem: false)
    }

    func dismissError() {
        errorMessage = nil
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let total = clock.duration
        let clamped = max(0, min(seconds, total > 0 ? total : seconds))
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        clock.currentTime = clamped
        updateNowPlaying()
        reportProgress(force: true)
        savePlaybackState()
    }

    func toggleShuffle() { setShuffle(!isShuffled) }

    func cycleRepeatMode() {
        switch repeatMode {
        case .repeatNone: repeatMode = .repeatAll
        case .repeatAll: repeatMode = .repeatOne
        case .repeatOne: repeatMode = .repeatNone
        }
    }

    func clearQueue() {
        reportStopped()
        streamIsParked = false
        queueGeneration = UUID()
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        player.replaceCurrentItem(with: nil)
        queue = []
        originalQueue = nil
        playbackSource = nil
        currentIndex = nil
        isPlaybackRequested = false
        isPlaying = false
        isShuffled = false
        clock.currentTime = 0
        clock.duration = 0
        errorMessage = nil
        NowPlayingCenter.shared.clear()
        clearSavedPlaybackState()
        // A full stop, unlike a pause, is the point at which whatever we
        // interrupted should be allowed to pick up again.
        deactivateAudioSession()
    }

    /// Removes every track after the currently playing one. When the current
    /// track is already last (or nothing is playing), the whole queue is cleared.
    func clearUpcoming() {
        guard let index = currentIndex, index + 1 < queue.count else {
            clearQueue()
            return
        }
        // Cutting the queue short is the listener ending it on purpose — an
        // extension in flight for the longer queue must not refill what was
        // just removed, and nor may a fresh one asked for by the removal
        // leaving the queue short.
        queueGeneration = UUID()
        heldQueueGeneration = queueGeneration
        removeFromQueue(atOffsets: IndexSet(integersIn: (index + 1) ..< queue.count))
    }

    func removeFromQueue(atOffsets offsets: IndexSet) {
        guard !offsets.isEmpty else { return }
        if offsets.count == queue.count {
            clearQueue()
            return
        }

        let oldCurrentIndex = currentIndex
        let currentEntryID = oldCurrentIndex.flatMap { queue.indices.contains($0) ? queue[$0].id : nil }
        let removedCurrentItem = oldCurrentIndex.map(offsets.contains) ?? false
        if removedCurrentItem {
            reportStopped()
        }
        let removedEntryIDs = Set(offsets.compactMap { queue.indices.contains($0) ? queue[$0].id : nil })
        queue.remove(atOffsets: offsets)
        originalQueue?.removeAll { removedEntryIDs.contains($0.id) }
        if let currentEntryID,
           let newCurrentIndex = queue.firstIndex(where: { $0.id == currentEntryID }) {
            currentIndex = newCurrentIndex
        } else if let oldCurrentIndex {
            // The playing track was removed: start the item that shifted into
            // its slot, but stay paused if that is how the user left us.
            let removedBefore = offsets.filter { $0 < oldCurrentIndex }.count
            let target = min(oldCurrentIndex - removedBefore, queue.count - 1)
            startPlayback(at: target, reportingPreviousItem: false, resuming: isPlaying)
        }
        updateNowPlaying()
        savePlaybackState()
        // Removing upcoming tracks can leave the listener short again —
        // Infinite Queue tops back up if it is on.
        maybeExtendQueue()
    }

    func moveQueue(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let currentEntryID = currentIndex.flatMap { queue.indices.contains($0) ? queue[$0].id : nil }
        queue.move(fromOffsets: offsets, toOffset: destination)
        if let currentEntryID {
            currentIndex = queue.firstIndex(where: { $0.id == currentEntryID })
        }
        updateNowPlaying()
        savePlaybackState()
        // A move can pull tracks out from ahead of the listener — the same
        // shortage a removal causes.
        maybeExtendQueue()
    }

    // MARK: - Shuffle

    private func setShuffle(_ enabled: Bool) {
        guard enabled != isShuffled else { return }
        let current = currentIndex.flatMap { queue.indices.contains($0) ? queue[$0] : nil }
        if enabled {
            originalQueue = queue
            var rest = queue
            if let current, let idx = rest.firstIndex(where: { $0.id == current.id }) {
                rest.remove(at: idx)
            }
            rest.shuffle()
            queue = (current.map { [$0] } ?? []) + rest
            currentIndex = current != nil ? 0 : currentIndex
        } else if let original = originalQueue {
            queue = original
            if let current, let idx = queue.firstIndex(where: { $0.id == current.id }) {
                currentIndex = idx
            }
            originalQueue = nil
        }
        isShuffled = enabled
        updateNowPlaying()
        savePlaybackState()
    }

    // MARK: - Infinite Queue

    /// Whether the listener's Infinite Queue is on, as the playback surface
    /// publishes it: nil while no backend is registered — the same standing
    /// down ``PreferencesStore/isBackendConfigured`` means for the player's
    /// button locally, and what a monitoring device reads for a source with
    /// nothing to switch.
    var infiniteQueueEnabled: Bool? {
        guard let preferences, preferences.isBackendConfigured else { return nil }
        return preferences.infiniteQueueEnabled
    }

    /// The surface's switch: flips this device's own preference, and the
    /// observation wired in ``configure(preferences:)`` tops the queue up on
    /// its heels while a listen is on.
    func toggleInfiniteQueue() {
        guard let preferences, preferences.isBackendConfigured else { return }
        preferences.infiniteQueueEnabled.toggle()
    }

    /// How many tracks may still be coming before Infinite Queue tops the
    /// queue up. Small enough that the fetch has room to land before the
    /// listener runs out, large enough that a few skipped tracks don't each
    /// fire a request of their own.
    private static let extensionThreshold = 3

    /// Tops the queue up from the backend when the listener is near its end
    /// and Infinite Queue is on: an album in order continues with the next
    /// album the backend picks, anything else grows with alchemy seeded from
    /// the queue so far (``QueueExtensionPlan``).
    ///
    /// Best-effort by design. The check runs on every queue event and is
    /// plain arithmetic when it declines; the fetch runs detached, one at a
    /// time, and a backend that cannot be reached just leaves the queue as it
    /// is — a failed top-up is not a playback failure and never surfaces as
    /// one. Appended tracks keep their picked order and skip anything already
    /// queued, so alchemy echoing a song back cannot duplicate it.
    private func maybeExtendQueue() {
        guard !isServerUnavailable else { return }
        guard let preferences, preferences.infiniteQueueEnabled else { return }
        guard queueGeneration != heldQueueGeneration else { return }
        guard let extender = queueExtender, extender.canExtend, let client else { return }
        guard let index = currentIndex, !isExtendingQueue else { return }
        guard queue.count - index - 1 <= Self.extensionThreshold else { return }

        let plan = QueueExtensionPlan.detect(queue: queue, currentIndex: index, isShuffled: isShuffled)
        let existingIDs = queue.compactMap(\.item.id)
        // Captured so the answer can be checked against the queue it was
        // fetched for: a play, a clear or a clear-upcoming while the request
        // was in flight means these tracks belong to a listen that is gone.
        let generation = queueGeneration
        // The listen's identity, sent so the backend can file this extension
        // under the listen's history. Captured with the generation: a new
        // listen mid-flight must not answer under the old listen's name.
        let listeningSession = listenId.uuidString
        isExtendingQueue = true
        playbackLogger.debug("Infinite Queue extending (\(plan == .general ? "alchemy" : "next album"), \(existingIDs.count) sources)")
        Task {
            let tracks: [BaseItemDto]?
            do {
                tracks = try await extender.tracks(for: plan, existingQueueIDs: existingIDs, listeningSession: listeningSession, client: client)
            } catch {
                playbackLogger.error("Infinite Queue could not extend the queue: \(error.localizedDescription, privacy: .public)")
                tracks = nil
            }
            isExtendingQueue = false
            guard generation == queueGeneration else {
                // The queue this was fetched for is gone, and the one that
                // replaced it was turned away while this request was in
                // flight — so it gets its own check now. Without it, a short
                // new queue was never extended at all.
                playbackLogger.debug("Discarded an Infinite Queue extension for a queue that has gone")
                maybeExtendQueue()
                return
            }
            guard let tracks else { return }
            let queued = Set(queue.compactMap(\.item.id))
            let fresh = tracks.filter { !queued.contains($0.id ?? "") }
            guard !fresh.isEmpty else { return }
            playbackLogger.info("Infinite Queue appended \(fresh.count) tracks")
            addToQueue(fresh)
        }
    }

    // MARK: - Playback internals

    private func startPlayback(
        at index: Int,
        reportingPreviousItem: Bool = true,
        resuming: Bool = true
    ) {
        guard let client, !client.policy.isBrowseOnly, queue.indices.contains(index) else { return }
        streamIsParked = false
        playbackLogger.debug("Loading queue index \(index) of \(self.queue.count)\(resuming ? " (playing)" : " (paused)")")
        let item = queue[index].item
        let nextPlaySessionId = UUID().uuidString
        let isDownloaded = client.policy.canDownload && downloads?.isDownloaded(item) == true
        if isServerUnavailable && !isDownloaded {
            currentIndex = index
            clock.duration = item.runtimeSeconds ?? 0
            parkStream(at: 0)
            return
        }
        let limit = isDownloaded ? nil : client.streamingBitrateLimit
        let streamURL: URL
        let mediaSourceID: String?
        do {
            mediaSourceID = try item.mediaSourceID(withinBitrateLimit: limit)
            if isDownloaded {
                guard let localURL = downloads?.localURL(forItemId: item.id ?? "") else {
                    throw JellyfinError.missingDownloadedFile
                }
                streamURL = localURL
            } else {
                streamURL = try client.streamURL(
                    itemId: item.id,
                    mediaSourceId: mediaSourceID,
                    playSessionId: nextPlaySessionId,
                    bitrateLimit: limit
                )
            }
        } catch {
            if reportingPreviousItem {
                reportStopped()
            }
            player.replaceCurrentItem(with: nil)
            currentIndex = index
            clock.currentTime = 0
            clock.duration = 0
            failPlayback(error)
            savePlaybackState()
            return
        }
        if reportingPreviousItem {
            reportStopped()
        }
        currentIndex = index
        playSessionId = nextPlaySessionId
        playingMediaSourceID = mediaSourceID
        errorMessage = nil
        // The loudness normalization this track was measured at, in dB — the
        // track's own gain or its album's, or none when the feature is off or
        // the item carries no gain. `0` is no normalization, which applies no
        // gain and leaves the player's volume as the user's own level.
        normalizationGain = preferences?.audioNormalizationEnabled == true
            ? item.loudnessNormalizationGain
            : 0
        let asset = AVURLAsset(url: streamURL)
        let playerItem = AVPlayerItem(asset: asset)
        if let limit { playerItem.preferredPeakBitRate = Double(limit) }
        observeStatus(of: playerItem)
        player.replaceCurrentItem(with: playerItem)
        clock.currentTime = 0
        clock.duration = item.runtimeSeconds ?? 0
        if resuming {
            startPlayer()
            isPlaying = true
            updateNowPlaying()
            reportStart()
        } else {
            isPlaybackRequested = false
            player.pause()
            isPlaying = false
            updateNowPlaying()
        }
        savePlaybackState()
        maybeExtendQueue()
    }

    private func finishPlayback() {
        clearQueue()
    }

    private func handleTrackEnd() {
        if repeatMode == .repeatOne {
            playbackLogger.debug("Track ended with Repeat One; replaying from the start")
            // Each pass is a play of its own: the one that just ended is
            // reported stopped and the replay starts a fresh play session.
            // Without the stop, the server saw one play with a start for
            // every loop and never counted any of them.
            reportStopped()
            playSessionId = UUID().uuidString
            seek(to: 0)
            startPlayer()
            isPlaying = true
            updateNowPlaying()
            reportStart()
        } else {
            playbackLogger.debug("Track ended; advancing the queue")
            next()
        }
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.streamIsParked else { return }
                self.clock.currentTime = time.seconds.isFinite ? time.seconds : 0
                // The lock screen works out the time between updates itself,
                // so it is only told again when something it can't
                // extrapolate changes: the length, or the transport state.
                var nowPlayingChanged = false
                if let itemDuration = self.player.currentItem?.duration.seconds,
                   itemDuration.isFinite, itemDuration > 0, itemDuration != self.clock.duration {
                    self.clock.duration = itemDuration
                    nowPlayingChanged = true
                }
                // `.waitingToPlayAtSpecifiedRate` means buffering or stalling,
                // which is still "playing" to the user and to the transport.
                // Treating only `.playing` as playing flipped the button back
                // to Play mid-stream and undid what `resume()` had just set.
                // This runs twice a second, but an assignment that leaves the
                // value as it was notifies no observer, so nothing re-renders.
                let status = self.player.timeControlStatus
                self.isPlaying = status != .paused
                if status != self.lastTimeControlStatus {
                    // Includes a stall and its recovery, which leave
                    // `isPlaying` alone but drift the extrapolated time.
                    self.lastTimeControlStatus = status
                    nowPlayingChanged = true
                }
                if nowPlayingChanged {
                    self.updateNowPlaying()
                }
                self.reportProgress(force: false)
                self.savePlaybackStateIfDue()
            }
        }
    }

    /// Saves the resume point when the app moves into the background so even
    /// a brief listen between periodic ticks is captured before suspension.
    private func setupBackgroundObserver() {
        #if os(iOS)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.savePlaybackState()
            }
        }
        #endif
    }

    private func setupEndObserver() {
        // `didPlayToEndTime` is the *natural* end of a track; the failure
        // notification is a different event handled in
        // ``setupFailureObserver()``. Swapping the two leaves the queue unable
        // to advance past a track that finishes normally.
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let endedItemIdentifier = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let endedItemIdentifier,
                      let currentItem = self.player.currentItem,
                      ObjectIdentifier(currentItem) == endedItemIdentifier
                else {
                    // Routine for a stale notification about an item we have
                    // already replaced; logged because "silently ignored" is
                    // exactly what a dead queue-advance looks like.
                    playbackLogger.debug("Discarded an end-of-track event for an item that is no longer current")
                    return
                }
                playbackLogger.info("Track at queue index \(self.currentIndex ?? -1) played to end")
                self.handleTrackEnd()
            }
        }
    }

    /// Handles failures that happen *during* playback (e.g. the connection drops
    /// mid-track), which arrive as a notification rather than a status change.
    private func setupFailureObserver() {
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let failedItemID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self,
                      let failedItemID,
                      let current = self.player.currentItem,
                      ObjectIdentifier(current) == failedItemID
                else { return }
                await self.handleFailure(of: current, error: error)
            }
        }
    }

    /// Observes the freshly-created item so a load failure (unreachable server,
    /// auth error, unplayable file) surfaces to the user instead of silently
    /// stalling — `AVPlayerItemDidPlayToEndTime` never fires for these.
    private func observeStatus(of item: AVPlayerItem) {
        itemStatusObserver?.invalidate()
        let observedItemID = ObjectIdentifier(item)
        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.player.currentItem,
                      ObjectIdentifier(current) == observedItemID,
                      current.status == .failed
                else { return }
                await self.handleFailure(of: current, error: current.error)
            }
        }
    }

    private func handleFailure(of item: AVPlayerItem, error: Error?) async {
        let statusCode = await Self.lastErrorStatusCode(of: item)
        var unplayable = false
        if client?.policy.requiresNativePlayback == true, !(400...599).contains(statusCode ?? 0) {
            unplayable = Self.isFormatFailure(error)
            // AVPlayer can report an ambiguous load failure for a format it
            // cannot open. Only a definite `false` from the asset counts;
            // a failed network request throws instead.
            if !unplayable, (error as? AVError)?.code == .failedToLoadMediaData {
                unplayable = (try? await item.asset.load(.isPlayable)) == false
            }
        }
        // Both lookups can suspend while the listener changes tracks.
        guard player.currentItem === item else { return }
        failPlayback(error, statusCode: statusCode, cannotTranscode: unplayable)
    }

    /// Stops on the failed track and publishes a message. We deliberately do not
    /// auto-skip: if the cause is server-wide (expired token, server asleep) that
    /// would storm through the whole queue firing errors and hide the real cause.
    private func failPlayback(_ error: Error?, statusCode: Int? = nil, cannotTranscode: Bool = false) {
        reportStopped(failed: true)
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        isPlaybackRequested = false
        player.pause()
        isPlaying = false
        let reason = Self.reason(from: error, statusCode: statusCode)
        let exceedsLimit = error as? JellyfinError == .remoteBitrateExceeded
        if cannotTranscode || (exceedsLimit && client?.policy.requiresNativePlayback == true) {
            errorMessage = JellyfinError.transcodingDisabled.errorDescription
            canRetryPlayback = false
        } else {
            let name = currentItem?.displayName ?? "this track"
            errorMessage = "Couldn’t play “\(name)”. \(reason)"
            canRetryPlayback = !exceedsLimit
        }
        updateNowPlaying()
        playbackLogger.error("Playback failed: \(reason, privacy: .public)")
    }

    /// Let the device's actual decoder decide what it can play. A network or
    /// authorization error must not be presented as a transcoding restriction.
    nonisolated static func isFormatFailure(_ error: Error?) -> Bool {
        guard let error else { return false }
        if let avError = error as? AVError {
            switch avError.code {
            case .fileFormatNotRecognized, .formatUnsupported, .decoderNotFound,
                 .decodeFailed, .undecodableMediaData, .invalidSourceMedia,
                 .fileFailedToParse, .failedToParse, .incompatibleAsset:
                return true
            default: break
            }
        }
        return isFormatFailure((error as NSError).userInfo[NSUnderlyingErrorKey] as? Error)
    }

    /// Fetches the HTTP status code of the item's most recent logged error.
    nonisolated private static func lastErrorStatusCode(of item: AVPlayerItem) async -> Int? {
        guard let log = await item.errorLog else { return nil }
        return log.events.last?.errorStatusCode
    }

    /// Builds a plain-language reason from an `AVFoundation`/`URL` error, favouring
    /// the concrete underlying error and the server's HTTP status when present.
    nonisolated static func reason(from error: Error?, statusCode: Int?) -> String {
        var parts: [String] = []
        if let statusCode, statusCode > 0 {
            parts.append("The server responded \(statusCode).")
            if let hint = httpHint(statusCode) { parts.append(hint) }
        }
        if let nsError = error as NSError? {
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            let detail = underlying?.localizedDescription ?? nsError.localizedDescription
            if !detail.isEmpty, !parts.contains(detail) {
                parts.append(detail)
            }
        }
        if parts.isEmpty {
            parts.append("The file couldn’t be played — it may be missing or in a format this device can’t decode.")
        }
        return parts.joined(separator: " ")
    }

    nonisolated static func httpHint(_ statusCode: Int) -> String? {
        switch statusCode {
        case 401: return "Your session may have expired — try signing out and back in."
        case 403: return "This account may not have permission to play it."
        case 404: return "The file wasn’t found on the server."
        case 500...599: return "The server had a problem sending the file."
        default: return nil
        }
    }

    // MARK: - Audio session

    /// Serial queue for audio-session configuration, activation/deactivation.
    ///
    /// `AVAudioSession.setCategory` and `setActive` can block while they
    /// coordinate with the audio system, so they must not run on the main
    /// thread. A serial queue also keeps the calls ordered: the category set at
    /// init lands before the first activation, and a rapid play-then-stop can't
    /// see the deactivation overtake the activation that was submitted first.
    private let audioSessionQueue = DispatchQueue(label: "net.aseriesoftubes.JellyJams.audioSession", qos: .userInitiated)

    /// Every path that starts the `AVPlayer` goes through here, so the audio
    /// session is claimed exactly once and only at the moment sound is about to
    /// come out.
    private func startPlayer() {
        isPlaybackRequested = true
        activateAudioSession()
        player.play()
    }

    /// Declares what kind of audio this app plays, without claiming the session.
    /// `.longFormAudio` lets Jelly Jams share the output route used by Music
    /// and Podcasts.
    ///
    /// The category only takes effect on activation, so setting it up front is
    /// free. Activation is the part that silences whatever else is playing,
    /// which is why it is deferred to ``activateAudioSession()``.
    ///
    /// Setting the category can block like activation does — the system flags
    /// it as a hang risk on the main thread while the session is active — so it
    /// rides ``audioSessionQueue`` too, which keeps it ordered before the first
    /// activation.
    ///
    /// On tvOS the non-mixable `.playback` category is also what qualifies the
    /// app as a Now Playing app: with the `audio` background mode declared, it
    /// lets playback continue under the screen saver and the idle-time Now
    /// Playing overlay, and populates Control Centre's Now Playing tile.
    private func prepareAudioSession() {
        #if os(iOS) || os(tvOS)
        audioSessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setCategory(
                    .playback,
                    mode: .default,
                    policy: .longFormAudio
                )
            } catch {
                playbackLogger.error("Could not set audio session category: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
    }

    /// Claims the audio session, interrupting other apps.
    ///
    /// Deliberately not done at sign-in: launching Jelly Jams, or signing in to
    /// browse, would stop whatever the user was already listening to before
    /// they had asked for a single track.
    ///
    /// The synchronous `setActive` blocks, so it is dispatched onto a
    /// background queue. The flag is flipped up front so a burst of transport
    /// actions doesn't each re-request the session while the first request is
    /// still in flight, and it is restored only if activation fails.
    private func activateAudioSession() {
        #if os(iOS) || os(tvOS)
        guard !isAudioSessionActive else { return }
        isAudioSessionActive = true
        audioSessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                playbackLogger.error("Could not activate audio session: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor in
                    self.isAudioSessionActive = false
                }
            }
        }
        #endif
    }

    /// Releases the audio session so another app can resume.
    ///
    /// Only on a full stop. A pause keeps the session, so resuming is instant
    /// and doesn't interrupt anything that filled the silence.
    private func deactivateAudioSession() {
        #if os(iOS) || os(tvOS)
        guard isAudioSessionActive else { return }
        isAudioSessionActive = false
        audioSessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            } catch {
                playbackLogger.error("Could not deactivate audio session: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
    }

    /// Watches for the ways playback stops without anyone touching this
    /// app's controls: an interruption (a phone call or another app taking
    /// the session on iOS; another app starting playback on tvOS) and, on
    /// iOS, an output route disappearing (headphones unplugged).
    ///
    /// Without these the transport goes on claiming to play silence after a
    /// call, and pulling headphones out sends the music to the built-in speaker
    /// at whatever volume it happened to be.
    ///
    /// The route-change pause stays iOS-only: on tvOS a route change is a
    /// deliberate output switch made from Control Centre — TV speakers to
    /// HomePod, say — which must keep playing, not pause.
    private func setupAudioSessionObservers() {
        #if os(iOS) || os(tvOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        sessionInactiveObserver = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                as? AVAudioSession.DeactivationContext
            Task { @MainActor [weak self] in
                guard let self else { return }
                // The app's own `setActive(false)` on a full stop also makes the
                // session inactive; that is a deliberate stop, not something
                // to react to. Everything else — a call, another app taking
                // the session, the system suspending us — is an interruption.
                guard context?.source != .app else {
                    playbackLogger.debug("Audio session went inactive at our own request (full stop); not an interruption")
                    return
                }
                self.handleInterruptionBegan()
            }
        }

        resumptionObserver = center.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                as? AVAudioSession.ResumptionContext
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleInterruptionEnded(shouldResume: context?.recommendation == .shouldResume)
            }
        }

        #if os(iOS)
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self,
                      let rawReason,
                      AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable
                else { return }
                self.handleOutputDeviceLost()
            }
        }
        #endif
        #endif
    }

    #if os(iOS) || os(tvOS)
    /// The system has already stopped our audio and taken the session away, so
    /// this only catches the published state up with what the user can hear.
    private func handleInterruptionBegan() {
        // Captured before `pause()`, which clears it.
        wasPlayingBeforeInterruption = isPlaybackRequested
        isAudioSessionActive = false
        playbackLogger.info("Audio session went inactive (was playing: \(self.wasPlayingBeforeInterruption))")
        guard isPlaybackRequested else { return }
        pause()
    }

    /// Resumes only when the system recommends it. A recommendation to stay
    /// paused — the user switched to another audio app — should leave us
    /// paused rather than fight for the speaker.
    private func handleInterruptionEnded(shouldResume: Bool) {
        let shouldRestart = shouldResume && wasPlayingBeforeInterruption
        wasPlayingBeforeInterruption = false
        playbackLogger.info("Interruption ended (system recommends resuming: \(shouldResume))")
        guard shouldRestart, currentItem != nil else { return }
        resume()
    }
    #endif

    #if os(iOS)
    /// Headphones or a Bluetooth device went away. `AVAudioSession` has already
    /// rerouted to the built-in speaker, so pause instead of playing the user's
    /// music out loud to the room.
    private func handleOutputDeviceLost() {
        guard isPlaybackRequested else { return }
        playbackLogger.info("Audio output device went away; pausing")
        pause()
    }
    #endif

    // MARK: - Now Playing

    private func updateNowPlaying() {
        NowPlayingCenter.shared.update(
            item: currentItem,
            queueIndex: currentIndex,
            queueCount: queue.count,
            source: playbackSource,
            isPlaying: isPlaying,
            currentTime: clock.currentTime,
            duration: clock.duration,
            artworkURL: isServerUnavailable ? nil : currentItem.flatMap { client?.artworkURL(for: $0, size: 600) },
            localArtworkURL: currentItem.flatMap { downloads?.localArtworkURL(for: $0) },
            canGoNext: canGoNext,
            canGoPrevious: canGoPrevious,
            isFavourite: isCurrentItemFavourite,
            isShuffled: isShuffled,
            repeatMode: repeatMode
        )
    }

    // MARK: - Reporting

    private func playbackState() -> PlaybackStateInfo? {
        guard let item = currentItem, let itemId = item.id else { return nil }
        return PlaybackStateInfo(
            canSeek: true,
            isMuted: false,
            isPaused: !isPlaying,
            item: item,
            itemID: itemId,
            mediaSourceID: playingMediaSourceID,
            playMethod: .directPlay,
            playSessionID: playSessionId,
            playlistItemID: item.playlistItemID,
            positionTicks: Ticks.ticks(fromSeconds: clock.currentTime),
            repeatMode: repeatMode
        )
    }

    private func playbackStop(failed: Bool = false) -> PlaybackStopInfo? {
        guard let item = currentItem, let itemId = item.id else { return nil }
        return PlaybackStopInfo(
            isFailed: failed,
            item: item,
            itemID: itemId,
            mediaSourceID: playingMediaSourceID,
            playSessionID: playSessionId,
            playlistItemID: item.playlistItemID,
            positionTicks: Ticks.ticks(fromSeconds: clock.currentTime)
        )
    }

    private func reportStart() {
        guard !isServerUnavailable, let client, let info = playbackState() else { return }
        hasActivePlayback = true
        lastProgressReport = now()
        enqueuePlaybackReport("start") {
            try await client.reportPlaybackStart(info)
        }
    }

    private func reportProgress(force: Bool) {
        guard !isServerUnavailable, hasActivePlayback, let client, let info = playbackState() else { return }
        if !force && now().timeIntervalSince(lastProgressReport) < 5 { return }
        lastProgressReport = now()
        enqueuePlaybackReport("progress") {
            try await client.reportPlaybackProgress(info)
        }
    }

    private func reportStopped(failed: Bool = false) {
        guard hasActivePlayback else { return }
        hasActivePlayback = false
        guard !isServerUnavailable, let client, let info = playbackStop(failed: failed) else { return }
        enqueuePlaybackReport(failed ? "failed" : "stop") {
            try await client.reportPlaybackStopped(info)
        }
    }

    private func enqueuePlaybackReport(
        _ event: String,
        operation: @escaping @Sendable () async throws -> Void
    ) {
        let previousTask = reportingTask
        reportingTask = Task {
            if let previousTask {
                await previousTask.value
            }
            do {
                try await operation()
            } catch {
                playbackLogger.error("Could not report playback \(event, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
