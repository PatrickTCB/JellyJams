import Foundation
import Observation

/// A visible screen reloads when either its query or the cached answer's
/// revision changes. Hidden screens can wait until they next appear.
struct LibraryLoadKey<Value: Equatable>: Equatable {
    let value: Value
    let revision: Int
}

/// Retains the state of every browsable library list for the lifetime of a
/// sign-in session.
///
/// Because each ``PagedItems`` lives here instead of inside its `View`,
/// returning to a list — or coming back from a pushed detail screen — restores
/// the pages already loaded, the chosen sort and the scroll position rather
/// than refetching from the top. The cache is emptied on sign-out so the next
/// account starts fresh, which also releases the ``JellyfinService`` each list
/// captured for paging.
@MainActor
@Observable
final class LibraryCache {
    private var models: [LibraryList: PagedItems]
    private(set) var revision = 0
    private(set) var historyRevision = 0

    init() {
        models = Self.freshModels()
    }

    /// The shared model for a list.
    ///
    /// Every list is seeded up front rather than created on first access,
    /// because ``SectionRootView`` calls this from its `body`. Creating a model
    /// lazily would mutate this cache — which the reading view observes —
    /// during that view's update: an update loop. A ``PagedItems`` costs
    /// nothing until it is asked to load, so there is no reason to defer it.
    func items(for list: LibraryList) -> PagedItems {
        guard let model = models[list] else {
            // Unreachable: `freshModels()` covers every case. Vending a
            // detached model keeps the lookup total without silently sharing
            // one list's state with another.
            assertionFailure("No cached model for \(list)")
            return PagedItems(list: list)
        }
        return model
    }

    /// Discards every cached list. Call on sign-out so a newly signed-in
    /// account never sees the previous one's library.
    func clear() {
        models = Self.freshModels()
        revision += 1
        historyRevision = 0
    }

    func loadKey<Value: Equatable>(_ value: Value) -> LibraryLoadKey<Value> {
        LibraryLoadKey(value: value, revision: revision)
    }

    func apply(_ changes: UserDataChanges) {
        guard !changes.byID.isEmpty else { return }
        for model in models.values { model.apply(changes) }
        if changes.affectsHistory { historyRevision += 1 }
    }

    /// A gap in notifications is not evidence of a library edit. Let visible
    /// lists check their cached rows in place, without restarting searches or
    /// detail screens. Hidden lists can wait until their next appearance.
    func requestRevalidation() {
        for model in models.values { model.requestRevalidation() }
    }

    /// LibraryChanged names ids, not types. A known edit invalidates the
    /// corresponding browse and favourite lists. New, unknown or structural
    /// changes can affect any page, including one the listener hasn't reached.
    /// Returns whether the separate Add to Playlist cache is affected too.
    func invalidate(changedIDs: Set<String>? = nil) -> Bool {
        var affected: Set<LibraryList.Content> = []
        var known: Set<String> = []
        if let changedIDs {
            for model in models.values {
                for item in model.items {
                    if let id = item.id?.jellyfinID, changedIDs.contains(id) {
                        known.insert(id)
                        affected.insert(model.list.content)
                    }
                    // Renaming an artist can change album and song labels
                    // and their server-side ordering, even if no song id was sent.
                    if !affected.contains(model.list.content), item.references(anyOf: changedIDs) {
                        affected.insert(model.list.content)
                    }
                }
            }
        }
        let all = known.isEmpty || known != changedIDs
        for model in models.values where all || affected.contains(model.list.content) {
            model.invalidate()
        }
        revision += 1
        return all || affected.contains(.playlists)
    }

    private static func freshModels() -> [LibraryList: PagedItems] {
        Dictionary(uniqueKeysWithValues: LibraryList.allCases.map { ($0, PagedItems(list: $0)) })
    }
}

private extension BaseItemDto {
    func references(anyOf ids: Set<String>) -> Bool {
        if let albumID, ids.contains(albumID.jellyfinID) { return true }
        for artist in (albumArtists ?? []) + (artistItems ?? []) {
            if let id = artist.id, ids.contains(id.jellyfinID) { return true }
        }
        return false
    }
}
