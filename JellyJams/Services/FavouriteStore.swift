import Foundation
import Observation

/// The single source of truth for which items are favourited.
///
/// A `BaseItemDto` carries the server's answer in `userData.isFavorite`, but
/// that snapshot is only as fresh as the request that produced it, and the same
/// track reaches the screen through several independent requests — the songs
/// list, an album's tracks, search results, the queue. Views used to each keep
/// their own `@State` copy and write to the server themselves, which meant a
/// favourite applied in one place was invisible everywhere else, and was lost
/// entirely as soon as the view was rebuilt from the original snapshot (for
/// example when a grid cell scrolled off screen and back).
///
/// Both confirmed local writes and other devices' changes override the
/// snapshot. A pending local tap takes precedence until its request settles.
@MainActor
@Observable
final class FavouriteStore {
    /// Items the user has changed this session, and what they changed them to.
    private var overrides: [String: Bool] = [:]
    /// Items with a write in flight, so the affordance can disable itself and
    /// a second tap can't race the first.
    private var inFlight: [String: Bool] = [:]
    private(set) var errorMessage: String?

    /// A confirmed addition or a gap in notifications can put new items in
    /// the favourite collection lists. A removal needs no extra server read.
    private(set) var collectionRevision = 0

    var confirmedRemovals: Set<String> {
        Set(overrides.compactMap { $0.value ? nil : $0.key })
    }

    @ObservationIgnored private var client: JellyfinService?
    /// A tap or live update during a background read takes precedence over it.
    @ObservationIgnored private var refreshingIDs: Set<String> = []

    /// Points the store at a new session, discarding the previous account's
    /// changes. Pass `nil` on sign-out.
    func configure(client: JellyfinService?) {
        guard client !== self.client else { return }
        self.client = client
        overrides = [:]
        inFlight = [:]
        refreshingIDs = []
        errorMessage = nil
    }

    /// Whether `item` is currently favourited, preferring a change made this
    /// session over the snapshot the item was fetched with.
    func isFavourite(_ item: BaseItemDto) -> Bool {
        guard let key = item.id?.jellyfinID else { return item.isFavorite }
        return inFlight[key] ?? overrides[key] ?? item.isFavorite
    }

    /// Whether a write for `item` is still in flight.
    func isBusy(_ item: BaseItemDto) -> Bool {
        guard let id = item.id else { return false }
        return inFlight[id.jellyfinID] != nil
    }

    /// Keep the latest server value behind an optimistic tap. If the write
    /// fails, removing the pending value reveals even an intervening update.
    func apply(_ changes: UserDataChanges) {
        for (id, data) in changes.byID {
            guard let value = data.isFavorite else { continue }
            refreshingIDs.remove(id)
            guard overrides[id] != value else { continue }
            overrides[id] = value
            // Socket messages don't say what kind of item changed. Ignore
            // the routine negative favourite flags sent with play counts.
            if value, inFlight[id] == nil { collectionRevision += 1 }
        }
    }

    /// Reconcile missed changes without ever falling back to the stale copy
    /// in a queue, search result or download. Failed reads are inconclusive.
    func revalidate() async {
        guard let client else { return }
        collectionRevision += 1
        guard !overrides.isEmpty else { return }
        refreshingIDs = Set(overrides.keys).subtracting(inFlight.keys)
        let states = try? await client.favouriteStates(for: Array(refreshingIDs))
        guard !Task.isCancelled, self.client === client else { return }
        for (id, value) in states ?? [:] where refreshingIDs.contains(id) && overrides[id] != value {
            overrides[id] = value
        }
        refreshingIDs = []
    }

    /// Flips `item`'s favourite state optimistically and tells the server,
    /// restoring the previous state if the write fails.
    func toggle(_ item: BaseItemDto) {
        guard let id = item.id else {
            errorMessage = JellyfinError.missingItemIdentifier.errorDescription
            return
        }
        guard let client else {
            errorMessage = JellyfinError.notAuthenticated.errorDescription
            return
        }
        let key = id.jellyfinID
        guard inFlight[key] == nil else { return }

        let newValue = !isFavourite(item)
        beginWrite(key: key, newValue: newValue)

        Task {
            do {
                try await sendWrite(id: id, itemType: item.itemType, key: key, newValue: newValue, client: client)
            } catch {
                guard self.client === client else { return }
                if !error.isCancellation {
                    errorMessage = error.userFacingMessage
                }
            }
        }
    }

    /// Sets `item`'s favourite state to an explicit value and awaits the
    /// server's answer — what a Siri "Love this song" needs to confirm the
    /// write before it speaks. A no-op when the item already holds the value
    /// or a write for it is in flight, the same rule a second tap follows.
    /// A failure throws rather than surfacing ``errorMessage``: the caller
    /// reports it in its own voice.
    func setFavourite(_ item: BaseItemDto, to newValue: Bool) async throws {
        guard let id = item.id else { throw JellyfinError.missingItemIdentifier }
        guard let client else { throw JellyfinError.notAuthenticated }
        let key = id.jellyfinID
        guard inFlight[key] == nil, isFavourite(item) != newValue else { return }
        beginWrite(key: key, newValue: newValue)
        try await sendWrite(id: id, itemType: item.itemType, key: key, newValue: newValue, client: client)
    }

    /// Marks a write pending, so the affordance disables itself and a second
    /// tap can't race the first.
    private func beginWrite(key: String, newValue: Bool) {
        refreshingIDs.remove(key)
        inFlight[key] = newValue
    }

    /// The write both entry points share: tell the server, record the
    /// confirmed override, and clear the pending flag either way. A changed
    /// account strands the answer — ``configure(client:)`` already reset the
    /// state it would have written.
    private func sendWrite(
        id: String,
        itemType: ItemType?,
        key: String,
        newValue: Bool,
        client: JellyfinService
    ) async throws {
        defer { inFlight[key] = nil }
        try await client.setFavourite(itemId: id, isFavorite: newValue)
        guard self.client === client else { return }
        overrides[key] = newValue
        if newValue, let itemType, [.musicAlbum, .musicArtist, .playlist].contains(itemType) {
            collectionRevision += 1
        }
    }

    func dismissError() {
        errorMessage = nil
    }
}
