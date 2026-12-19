import Foundation
import Network
import OSLog

/// Follows one remote device's playback session: polls its `GET /session`
/// every five seconds, resolves the queue's identifiers against this
/// device's own signed-in server, and keeps a ticking clock extrapolated
/// between polls so the elapsed time moves smoothly.
///
/// Conforms to ``PlaybackSurface`` so the player UI renders it exactly like
/// local playback. The surface's actions are forwarded as `POST /control`
/// commands for the source to apply to its own player; the one that does
/// more than steer is ``takeOver()``, the "Move playback session here"
/// button. Seeking stays local — the remote scrubber is greyed, and its one
/// action is the takeover.
@MainActor
@Observable
final class RemotePlaybackMonitor: PlaybackSurface {
    let device: HandoverDevice

    private(set) var queue: [QueueEntry] = []
    private(set) var currentIndex: Int?
    private(set) var isPlaying = false
    private(set) var isShuffled = false
    private(set) var repeatMode: RepeatMode = .repeatNone
    /// The source's Infinite Queue switch, as its snapshots publish it: nil
    /// until the first one lands, and while the source has no backend
    /// registered — the player's button stands down on it either way.
    private(set) var infiniteQueueEnabled: Bool?
    private(set) var errorMessage: String?
    private(set) var playbackSource: BaseItemDto?
    let clock = PlaybackClock()

    var currentItem: BaseItemDto? {
        guard let index = currentIndex, queue.indices.contains(index) else { return nil }
        return queue[index].item
    }

    var isRemote: Bool { true }

    var canGoNext: Bool {
        guard let index = currentIndex else { return false }
        return index + 1 < queue.count || (repeatMode == .repeatAll && !queue.isEmpty)
    }

    var canGoPrevious: Bool { currentIndex != nil }

    var visibleQueueStartIndex: Int {
        guard let index = currentIndex, queue.indices.contains(index) else { return 0 }
        return max(0, index - PlayerController.visibleHistoryCount)
    }

    private let client: JellyfinService
    private let token: String
    private weak var downloads: DownloadStore?
    private let onLost: @MainActor () -> Void
    /// The wait between `/session` polls. Five seconds is the cadence a
    /// monitor keeps; tests shrink it so a flow runs at full speed.
    private let pollInterval: Duration

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var sendChain: Task<Void, Never>?
    @ObservationIgnored private var lastSnapshot: HandoverSnapshot?
    /// The entry ids the queue was last built from — a change means the
    /// source's queue changed and the items need resolving again.
    @ObservationIgnored private var lastEntryKey: [UUID]?
    /// Guards an in-flight item fetch against a newer queue arriving while
    /// it runs — the same generation trick the player keeps.
    @ObservationIgnored private var fetchGeneration = UUID()
    @ObservationIgnored private var consecutiveFailures = 0

    init(
        device: HandoverDevice,
        client: JellyfinService,
        token: String,
        downloads: DownloadStore?,
        pollInterval: Duration = .seconds(5),
        onLost: @escaping @MainActor () -> Void
    ) {
        self.device = device
        self.client = client
        self.token = token
        self.downloads = downloads
        self.pollInterval = pollInterval
        self.onLost = onLost
    }

    func start() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                try? await Task.sleep(for: self.pollInterval)
            }
        }
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                self.tick()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        tickTask?.cancel()
        tickTask = nil
        sendChain?.cancel()
        sendChain = nil
    }

    // MARK: - Polling

    private func pollOnce() async {
        do {
            let response = try await HandoverHTTPClient.get(
                endpoint: device.endpoint,
                path: "/session",
                token: token
            )
            guard response.status == 200 else { throw HandoverError.refused(response) }
            let snapshot = try JSONDecoder().decode(HandoverSnapshot.self, from: response.body)
            consecutiveFailures = 0
            apply(snapshot)
        } catch {
            if error.isCancellation { return }
            consecutiveFailures += 1
            if consecutiveFailures >= 3 {
                handoverLogger.info("Lost contact with \(self.device.name, privacy: .public)")
                onLost()
            }
        }
    }

    private func apply(_ snapshot: HandoverSnapshot) {
        lastSnapshot = snapshot
        isPlaying = snapshot.isPlaying
        isShuffled = snapshot.isShuffled
        repeatMode = snapshot.repeatMode
        infiniteQueueEnabled = snapshot.infiniteQueueEnabled
        playbackSource = snapshot.source.flatMap { saved in
            ItemType(rawValue: saved.type).map { BaseItemDto(id: saved.id, name: saved.name, type: $0) }
        }
        clock.duration = snapshot.duration
        clock.currentTime = Self.extrapolatedTime(snapshot: snapshot, now: Date())
        // The index only means something against the queue it came with;
        // while a new queue's items are still resolving, the old current
        // track stays on screen rather than pointing at the wrong row.
        let entryKey = snapshot.queue.map(\.entryId)
        if queue.map(\.id) == entryKey {
            currentIndex = snapshot.currentIndex
        }
        if entryKey != lastEntryKey {
            lastEntryKey = entryKey
            let generation = UUID()
            fetchGeneration = generation
            Task { await fetchItems(for: snapshot, generation: generation) }
        }
    }

    /// Resolves the queue's item ids against this device's server — one
    /// batched lookup, the way queue restore does. Unresolved entries keep
    /// their place (a download, or a bare stub) so indices stay aligned with
    /// the source's; a failed lookup is retried on the next poll.
    private func fetchItems(for snapshot: HandoverSnapshot, generation: UUID) async {
        let uniqueIDs = Array(Set(snapshot.queue.map(\.itemId).filter { !$0.isEmpty }))
        var itemsByID: [String: BaseItemDto] = [:]
        var lookupFailed = false
        do {
            for item in try await client.tracks(byIds: uniqueIDs) {
                if let id = item.id { itemsByID[id] = item }
            }
        } catch {
            lookupFailed = true
            for id in uniqueIDs {
                if let track = downloads?.downloadedTrack(id: id) { itemsByID[id] = track }
            }
        }
        guard generation == fetchGeneration else { return }
        queue = snapshot.queue.map { entry in
            let item = itemsByID[entry.itemId]
                ?? downloads?.downloadedTrack(id: entry.itemId)
                ?? BaseItemDto(id: entry.itemId, name: entry.itemId, type: .audio)
            return QueueEntry(id: entry.entryId, item: item)
        }
        currentIndex = snapshot.currentIndex
        if lookupFailed {
            // Try again on the next poll rather than leaving stubs forever.
            lastEntryKey = nil
        }
    }

    private func tick() {
        guard let snapshot = lastSnapshot, snapshot.isPlaying else { return }
        clock.currentTime = Self.extrapolatedTime(snapshot: snapshot, now: Date())
    }

    /// The position the source is at *now*: its reported position plus the
    /// time since it reported, while playing — the lock screen's trick.
    /// Pure so the math can be unit-tested without a network or a clock.
    nonisolated static func extrapolatedTime(snapshot: HandoverSnapshot, now: Date) -> Double {
        guard snapshot.isPlaying else { return snapshot.currentTime }
        let elapsed = now.timeIntervalSince1970 - snapshot.positionAsOf
        let value = snapshot.currentTime + max(0, elapsed)
        return snapshot.duration > 0 ? min(value, snapshot.duration) : value
    }

    // MARK: - Takeover

    /// Asks the source to hand the listen over. On success the source has
    /// paused and answered its exact position; the caller adopts the
    /// snapshot and, once it lands, ends monitoring. On failure the monitor
    /// stays up and ``errorMessage`` says why.
    func takeOver() async -> HandoverSnapshot? {
        do {
            let response = try await HandoverHTTPClient.post(
                endpoint: device.endpoint,
                path: "/takeover",
                token: token,
                timeout: 8
            )
            guard response.status == 200 else { throw HandoverError.refused(response) }
            return try JSONDecoder().decode(HandoverSnapshot.self, from: response.body)
        } catch {
            if !error.isCancellation {
                errorMessage = error.userFacingMessage
            }
            return nil
        }
    }

    func dismissError() { errorMessage = nil }

    /// The source answered a takeover and paused, but its listen couldn't
    /// land here. The monitor carries on following, says why, and puts the
    /// source back to playing when it was.
    func takeoverDidNotLand(resumingSource: Bool) {
        errorMessage = "Couldn’t move playback here. None of the songs in the queue could be loaded on this device."
        if resumingSource { send(HandoverControl(action: .play)) }
    }

    // MARK: - Remote control (POST /control)

    func togglePlayPause() { send(HandoverControl(action: .togglePlayPause)) }
    func next() { send(HandoverControl(action: .next)) }
    func previous() { send(HandoverControl(action: .previous)) }
    func toggleShuffle() { send(HandoverControl(action: .toggleShuffle)) }
    func cycleRepeatMode() { send(HandoverControl(action: .cycleRepeat)) }
    func toggleInfiniteQueue() { send(HandoverControl(action: .toggleInfiniteQueue)) }
    func clearUpcoming() { send(HandoverControl(action: .clearUpcoming)) }

    /// Starts a whole new listen on the source: the ids travel in order and
    /// the source resolves them against its own server, the way an append
    /// does. The audio-only filter and index remap mirror the local player's
    /// own play, so the requested start position names the same track there.
    func play(_ items: [BaseItemDto], startAt index: Int, shuffled: Bool, source: BaseItemDto?) {
        let audio = items.enumerated().filter { $0.element.itemType == .audio || $0.element.itemType == nil }
        let ids = audio.compactMap { $0.element.id }
        guard !ids.isEmpty else { return }
        let startIndex = audio.firstIndex { $0.offset == index } ?? 0
        send(HandoverControl(
            action: .playItems,
            itemIds: ids,
            startIndex: startIndex,
            shuffled: shuffled,
            source: source.flatMap { item in
                guard let id = item.id, let type = item.itemType else { return nil }
                return HandoverSource(id: id, type: type.rawValue, name: item.name)
            }
        ))
    }

    func play(atQueueIndex index: Int) {
        guard queue.indices.contains(index) else { return }
        send(HandoverControl(action: .playAt, entryId: queue[index].id))
    }

    func addToQueue(_ items: [BaseItemDto]) {
        let ids = items.compactMap(\.id)
        guard !ids.isEmpty else { return }
        send(HandoverControl(action: .addToQueue, itemIds: ids))
    }

    func playNext(_ items: [BaseItemDto]) {
        let ids = items.compactMap(\.id)
        guard !ids.isEmpty else { return }
        send(HandoverControl(action: .playNext, itemIds: ids))
    }

    func removeFromQueue(atOffsets offsets: IndexSet) {
        let ids = offsets.compactMap { queue.indices.contains($0) ? queue[$0].id : nil }
        guard !ids.isEmpty else { return }
        send(HandoverControl(action: .removeFromQueue, entryIds: ids))
    }

    /// Reorder commands the source too, the same id-naming the other queue
    /// edits use: the moved entries travel in queue order, with the entry
    /// they land in front of as the anchor — nil when the block moves to
    /// the end. The anchor is computed against the snapshot's queue, so a
    /// source whose queue has moved on since still moves the intended
    /// entries rather than whichever ones now sit at a remembered offset.
    func moveQueue(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let moved = offsets.filter { queue.indices.contains($0) }.sorted()
        guard !moved.isEmpty else { return }
        // `destination` names a gap in the queue as it was before the drag,
        // so every moved entry ahead of it leaves the gap one slot earlier
        // in the queue that remains once the block is lifted out. The entry
        // sitting at that gap is what the source must insert before.
        let movedSet = Set(moved)
        let remaining = queue.enumerated().filter { !movedSet.contains($0.offset) }.map { $0.element }
        let insertAt = min(max(destination - moved.filter { $0 < destination }.count, 0), remaining.count)
        let anchor = remaining.indices.contains(insertAt) ? remaining[insertAt].id : nil
        send(HandoverControl(
            action: .moveQueue,
            entryIds: moved.map { queue[$0].id },
            destinationEntryId: anchor
        ))
    }

    /// Seeking stays local: a monitored scrubber is greyed out, its one
    /// action being "Move playback session here".
    func seek(to seconds: Double) {}

    /// Sends a command and refreshes immediately on success so the UI
    /// answers the tap rather than waiting for the next five-second poll.
    /// Sends are chained so rapid taps (skip, skip) reach the source in tap
    /// order rather than racing. Failures surface through ``errorMessage``;
    /// the poll loop keeps the state honest regardless.
    private func send(_ command: HandoverControl) {
        let previous = sendChain
        sendChain = Task {
            await previous?.value
            do {
                let body = try JSONEncoder().encode(command)
                let response = try await HandoverHTTPClient.post(
                    endpoint: device.endpoint,
                    path: "/control",
                    token: token,
                    body: body
                )
                guard response.status == 204 else { throw HandoverError.refused(response) }
                await pollOnce()
            } catch {
                if !error.isCancellation {
                    errorMessage = error.userFacingMessage
                }
            }
        }
    }
}
