#if !os(tvOS)
import CoreSpotlight
import Foundation
import Observation
import OSLog

private let spotlightLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "net.aseriesoftubes.JellyJams",
    category: "Spotlight"
)

/// Downloads and pins can change while Jellyfin is unreachable. Publish
/// them independently of the three server lists, which each retain their
/// last complete answer through a failed refresh.
@MainActor
@Observable
final class SpotlightIndexer: NSObject {
    private let session: SessionStore
    private let downloads: DownloadStore
    private let pins: PinnedItemsStore
    private let favouriteStore: FavouriteStore
    private let delay: Duration
    private var favourites: SpotlightSelection.Favourites = [:]
    private var owner: JellyfinService?
    private var revision = 0
    @ObservationIgnored private var requestedIDs: Set<SpotlightItem.ID>? = []
    @ObservationIgnored private var acknowledgements: [() -> Void] = []
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var publishing: Task<Void, Never>?
    @ObservationIgnored private var observing: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?

    init(
        session: SessionStore, downloads: DownloadStore, pins: PinnedItemsStore,
        favourites: FavouriteStore, cache: LibraryCache, index: (any SpotlightIndex)? = nil,
        delay: Duration = .milliseconds(600)
    ) {
        self.session = session
        self.downloads = downloads
        self.pins = pins
        self.favouriteStore = favourites
        self.delay = delay
        super.init()
        let index = index ?? SystemSpotlightIndex(delegate: self)

        observing = Task { [weak self] in
            for await _ in Observations({
                (session.client, session.serverReachable, favourites.collectionRevision, cache.revision)
            }) {
                self?.refreshFavourites()
            }
        }

        // A single consumer prevents a slow insert from landing after a
        // sign-out's delete. Let a burst of downloads share the next pass.
        publishing = Task(priority: .utility) { [weak self] in
            var writer = SpotlightWriter(index: index)
            for await (selection, _) in Observations({ [weak self] in (self?.selection(), self?.revision) }) {
                guard self != nil, !Task.isCancelled else { return }
                let requests = self?.acknowledgements ?? []
                let ids = self?.requestedIDs
                self?.acknowledgements.removeAll()
                self?.requestedIDs = []
                do {
                    try await writer.update(selection, reindex: ids)
                    self?.retry?.cancel()
                } catch {
                    if !Task.isCancelled { self?.retryWrite() }
                }
                for acknowledge in requests { acknowledge() }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    isolated deinit {
        observing?.cancel()
        refreshing?.cancel()
        publishing?.cancel()
        retry?.cancel()
        for acknowledge in acknowledgements { acknowledge() }
    }

    private func selection() -> SpotlightSelection? {
        guard let user = session.currentUser, let client = session.client else { return nil }
        return SpotlightSelection(
            account: SpotlightItem.ID.account(for: user),
            serverId: user.serverId,
            downloads: session.canDownload ? downloads : nil,
            pins: pins.entries,
            favourites: owner === client ? favourites : [:],
            removals: favouriteStore.confirmedRemovals
        )
    }

    /// Catch missed changes on servers without a working socket. Switching
    /// back and forth between the app and Spotlight shouldn't keep refetching.
    func refreshIfNeeded() {
        guard refreshing == nil else { return }
        if let lastRefresh, lastRefresh.duration(to: .now) < .seconds(15 * 60) { return }
        refreshFavourites()
    }

    private func refreshFavourites() {
        refreshing?.cancel()
        refreshing = nil
        lastRefresh = nil
        if session.client !== owner {
            owner = session.client
            favourites = [:]
        }
        guard session.serverReachable, let client = session.client, let user = session.currentUser else { return }
        let account = SpotlightItem.ID.account(for: user)
        let library = session.library
        refreshing = Task(priority: .utility) { [weak self, delay] in
            // Coalesce a scan's library changes and the socket echo of a tap.
            do { try await Task.sleep(for: delay) } catch { return }
            var complete = true
            await withTaskGroup(of: (SpotlightItem.Kind, [SpotlightItem]?).self) { group in
                for kind in [SpotlightItem.Kind.album, .artist, .playlist] {
                    group.addTask {
                        let items = try? await SpotlightSelection.loadFavourites(kind, account: account, library: library)
                        return (kind, items)
                    }
                }
                for await (kind, items) in group {
                    guard !Task.isCancelled, let self, self.session.client === client else { return }
                    if let items {
                        self.favourites[kind] = items
                    } else {
                        complete = false
                    }
                }
            }
            guard !Task.isCancelled, let self, session.client === client else { return }
            refreshing = nil
            if complete { lastRefresh = .now }
        }
    }

    private func retryWrite() {
        spotlightLog.error("Could not update the music index; will retry")
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.revision += 1
        }
    }
}

extension SpotlightIndexer: CSSearchableIndexDelegate {
    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledge: @escaping () -> Void
    ) {
        requestReindex(nil, acknowledge: acknowledge)
    }

    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler acknowledge: @escaping () -> Void
    ) {
        requestReindex(identifiers, acknowledge: acknowledge)
    }

    private nonisolated func requestReindex(_ identifiers: [String]?, acknowledge: @escaping () -> Void) {
        // Core Spotlight's one-shot completion has no Sendable annotation.
        // Hand it to the main actor once; only the publisher calls it.
        nonisolated(unsafe) let callback = acknowledge
        Task { @MainActor in
            if let identifiers {
                requestedIDs?.formUnion(identifiers.compactMap(SpotlightItem.ID.init(identifier:)))
            } else {
                requestedIDs = nil
            }
            acknowledgements.append(callback)
            revision += 1
            refreshIfNeeded()
        }
    }
}
#endif
