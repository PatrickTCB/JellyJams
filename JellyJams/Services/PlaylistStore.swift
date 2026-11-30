import Foundation
import Observation

/// One completed playlist write, as the root-hosted sensory feedback reports
/// it. Every outcome carries a fresh token so two identical results in a row
/// still change the trigger — and fire — for each write.
struct PlaylistOutcome: Equatable {
    let succeeded: Bool
    let token = UUID()
}

/// Caches the signed-in user's audio playlists so "Add to Playlist" menus can
/// be built instantly instead of hitting the server once per menu.
@MainActor
@Observable
final class PlaylistStore {
    private(set) var playlists: [BaseItemDto] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// Errors raised by "Add to Playlist"-style actions in context menus. The
    /// menu is usually on its way out by the time the request fails, so these
    /// are hosted by the root container rather than the affordance that raised
    /// them. Kept separate from ``errorMessage``, which covers background
    /// cache refreshes that shouldn't interrupt the user with an alert.
    private(set) var actionErrorMessage: String?
    /// The last playlist write's outcome, for the root container's sensory
    /// feedback — hosted there for the same reason as the alert: the menu
    /// that raised the write has dismissed by the time the answer lands.
    private(set) var playlistOutcome: PlaylistOutcome?

    /// How long a cached list is trusted before a menu triggers a refresh.
    private let staleInterval: TimeInterval = 300
    /// Failed attempts are retried sooner, but not so often that a server
    /// outage turns into one request per grid cell that scrolls into view.
    private let retryInterval: TimeInterval = 30

    @ObservationIgnored private var client: JellyfinService?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var lastAttemptSucceeded = false

    var hasPlaylists: Bool { !playlists.isEmpty }

    /// Points the store at a new session, discarding anything cached for the
    /// previous one. Pass `nil` on sign-out.
    func configure(client: JellyfinService?) {
        guard client !== self.client else { return }
        cancelLoad()
        self.client = client
        playlists = []
        lastAttempt = nil
        lastAttemptSucceeded = false
        errorMessage = nil
        isLoading = false
        if client != nil { refresh() }
    }

    /// Reloads only when nothing has been fetched yet or the cache has gone
    /// stale. Safe to call from every menu or cell that might need playlists.
    func refreshIfNeeded() {
        guard client != nil, loadTask == nil else { return }
        guard let lastAttempt else {
            refresh()
            return
        }
        let interval = lastAttemptSucceeded ? staleInterval : retryInterval
        if Date().timeIntervalSince(lastAttempt) >= interval { refresh() }
    }

    /// Starts a load, replacing any in-flight one so a response that predates
    /// a newly created playlist can never overwrite fresher state.
    func refresh() {
        guard let client else { return }
        loadTask?.cancel()
        let requestGeneration = UUID()
        generation = requestGeneration
        isLoading = true
        errorMessage = nil
        loadTask = Task { [weak self] in
            let outcome: Result<[BaseItemDto], Error>
            do {
                outcome = .success(try await client.getPlaylists())
            } catch {
                outcome = .failure(error)
            }
            guard let self, generation == requestGeneration else { return }
            switch outcome {
            case .success(let loaded):
                playlists = loaded
                lastAttemptSucceeded = true
            case .failure(let error):
                if !error.isCancellation {
                    errorMessage = error.userFacingMessage
                }
                lastAttemptSucceeded = false
            }
            lastAttempt = Date()
            isLoading = false
            loadTask = nil
        }
    }

    func add(itemIds: [String], toPlaylistWithId playlistId: String?) async throws {
        try await recordingOutcome {
            guard let client else { throw JellyfinError.notAuthenticated }
            try await client.addItemsToPlaylist(playlistId: playlistId, itemIds: itemIds)
        }
    }

    /// Creates a playlist seeded with `itemIds` and reloads the cache so the
    /// new playlist appears in menus immediately. The server creates the
    /// playlist before the seeding steps can fail, so the cache is reconciled
    /// whatever the outcome.
    func createPlaylist(named name: String, itemIds: [String]) async throws {
        try await recordingOutcome {
            guard let client else { throw JellyfinError.notAuthenticated }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw JellyfinError.emptyPlaylistName }
            defer { refresh() }
            try await client.createPlaylist(name: trimmed, itemIds: itemIds)
        }
    }

    /// Deletes a playlist and reloads the cache so it disappears from menus
    /// immediately.
    func deletePlaylist(id: String) async throws {
        try await recordingOutcome {
            guard let client else { throw JellyfinError.notAuthenticated }
            defer { refresh() }
            try await client.deletePlaylist(playlistId: id)
        }
    }

    func dismissError() {
        errorMessage = nil
    }

    func dismissActionError() {
        actionErrorMessage = nil
    }

    /// Records an error raised by a playlist action in a context menu so the
    /// root-hosted alert can present it.
    func presentActionError(_ message: String?) {
        actionErrorMessage = message
    }

    /// Runs a playlist write, recording its outcome for the root-hosted
    /// sensory feedback either way. A cancellation is no outcome — the same
    /// rule the alerts follow.
    private func recordingOutcome<T>(_ work: () async throws -> T) async rethrows -> T {
        do {
            let result = try await work()
            playlistOutcome = PlaylistOutcome(succeeded: true)
            return result
        } catch {
            if !error.isCancellation {
                playlistOutcome = PlaylistOutcome(succeeded: false)
            }
            throw error
        }
    }

    private func cancelLoad() {
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
    }
}
