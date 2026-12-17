import SwiftUI

/// The state of one browsable library list: which sort is applied, the pages
/// loaded so far, and the current loading/error status.
///
/// Instances are owned by ``LibraryCache`` rather than by a `View`, so a list
/// keeps its items, its sort selection and its scroll position when the user
/// navigates away and comes back.
@MainActor
@Observable
final class PagedItems {
    /// Fetches one page given a start index and a limit. Production loads go
    /// through ``LibraryRepository``; tests supply their own to exercise paging
    /// without a server.
    typealias PageLoader = (Int, Int) async throws -> BaseItemDtoQueryResult

    private(set) var items: [BaseItemDto] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var total = 0
    private(set) var hasLoadedOnce = false
    /// Bumped every time a page load settles — success, failure or cancellation.
    /// A row keys its pagination `.task` on this so the last visible row
    /// re-checks once a load finishes: a trigger that arrived while a load was
    /// in flight is retried rather than lost. It only changes when a load
    /// *ends*, so starting a load never cancels the task that started it.
    private(set) var settledLoads = 0

    /// The user's sort selection, bound directly by the toolbar controls.
    /// Changing either re-keys ``query`` so the next ``load(from:)`` refetches,
    /// and both persist for as long as the list stays cached.
    var sortBy: SortBy
    var sortOrder: SortOrder

    let list: LibraryList

    private let pageSize: Int
    @ObservationIgnored private var loader: PageLoader?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var nextStartIndex = 0
    @ObservationIgnored private var reachedEnd = false
    /// Identifies the query behind the currently loaded items, so a view that
    /// re-appears can tell "same list, keep it" from "sort changed, reload".
    @ObservationIgnored private var loadedQuery: LibraryQuery?
    @ObservationIgnored private var needsRevalidation = false
    private var revision = 0

    init(list: LibraryList, pageSize: Int? = nil) {
        self.list = list
        self.pageSize = pageSize ?? list.pageSize
        self.sortBy = list.defaultSortBy
        self.sortOrder = list.defaultSortOrder
    }

    /// The list plus its current sort — what ``load(from:)`` will fetch, and a
    /// stable value for a view's `.task(id:)`.
    var query: LibraryQuery { query(nameFilter: nil) }

    /// ``query`` narrowed to one side of the playlist-name split. The playlist
    /// and Mixtapes screens key their load task on this, so registering with
    /// the backend, or a change to the ending it reports, re-keys the query
    /// and refetches — the same mechanism a sort change already uses.
    func query(nameFilter: PlaylistNameFilter?) -> LibraryQuery {
        LibraryQuery(list: list, sortBy: sortBy, sortOrder: sortOrder, nameFilter: nameFilter)
    }

    /// Sort fields this list offers, for its toolbar menu.
    var sortOptions: [SortBy] { list.sortOptions }

    var isEmpty: Bool { items.isEmpty }
    var canLoadMore: Bool { !reachedEnd }

    func loadKey(_ query: LibraryQuery? = nil) -> LibraryLoadKey<LibraryQuery> {
        LibraryLoadKey(value: query ?? self.query, revision: revision)
    }

    /// Retire both the cursor and any older in-flight response. SwiftUI's
    /// load key asks again only for visible pages, retaining the chosen sort.
    func invalidate() {
        guard loader != nil else { return }
        resetPages()
        loadedQuery = nil
        loader = nil
        revision += 1
    }

    /// Ask the view's existing load task for a silent refresh. A random
    /// order cannot be reproduced, so leave it alone until an explicit reload.
    func requestRevalidation() {
        guard hasLoadedOnce, !isLoading, errorMessage == nil, loadedQuery?.sortBy != .random else { return }
        needsRevalidation = true
        revision += 1
    }

    func apply(_ changes: UserDataChanges) {
        guard loader != nil else { return }
        var needsReload = isLoading
        var additions = Set<String>()
        if list.filters != nil {
            additions = Set(changes.byID.compactMap { $0.value.isFavorite == true ? $0.key : nil })
        }
        for index in items.indices {
            guard let id = items[index].id?.jellyfinID, let update = changes.byID[id] else { continue }
            additions.remove(id)
            if list.filters != nil && update.isFavorite == false { needsReload = true }
            if let updated = changes.updated(items[index]) {
                generation = UUID() // Retire a background read that predates the notification.
                items[index] = updated
            }
        }
        // A favourite can have entered a page we don't have. A listen can
        // similarly bring an unseen song to the front of a history sort.
        if needsReload || !additions.isEmpty || (changes.affectsHistory && (sortBy == .datePlayed || sortBy == .playCount)) {
            invalidate()
        }
    }

    // MARK: - Loading

    /// Loads the first page unless the current ``query`` is already loaded.
    ///
    /// Safe to call on every appearance: returning from a pushed detail screen
    /// keeps the existing items, while a changed sort or a previous failure
    /// triggers a fresh load.
    func load(from repository: LibraryRepository) async {
        await load(query, from: repository)
    }

    /// ``load(from:)`` for a list the caller described itself — one narrowed by
    /// a name filter, which only the screen that knows the app's backend
    /// registration can build.
    func load(_ query: LibraryQuery, from repository: LibraryRepository) async {
        await load(query) { startIndex, limit in
            try await repository.page(query, startIndex: startIndex, limit: limit)
        }
    }

    /// Core of ``load(from:)``, split out so tests can drive paging directly.
    func load(_ query: LibraryQuery, using loader: @escaping PageLoader) async {
        if query == loadedQuery, hasLoadedOnce, errorMessage == nil {
            if needsRevalidation { await revalidate(using: loader) }
            return
        }
        loadedQuery = query
        await start(loader)
    }

    /// Discards the loaded pages and fetches the first one again.
    func reload() async {
        guard let loader else { return }
        await start(loader)
    }

    func loadNextPage() async {
        guard let loader, !isLoading else { return }
        await loadPage(loader: loader)
    }

    /// Call from the last visible row to trigger the next page.
    func loadMoreIfNeeded(_ item: BaseItemDto) async {
        // Only the last visible row may trigger the next page: a row that
        // isn't the final one in the loaded window has nothing more to offer.
        // A displayed error is left to the Retry button rather than retried
        // automatically, so a settled-but-failed load can't loop.
        guard items.last?.id == item.id, canLoadMore, !isLoading, errorMessage == nil else { return }
        await loadNextPage()
    }

    // MARK: - Internals

    /// Fetch the loaded window in one request, keeping the visible rows and
    /// cursor intact on failure. A server-side page cap is not a deletion:
    /// only shrink the window if the server confirms the new total.
    private func revalidate(using loader: PageLoader) async {
        guard !isLoading else { return }
        needsRevalidation = false
        let request = UUID()
        generation = request
        guard let result = try? await loader(0, max(pageSize, nextStartIndex)),
              !Task.isCancelled, generation == request, (result.startIndex ?? 0) == 0,
              let rows = result.items, rows.count >= nextStartIndex || rows.count == result.totalRecordCount
        else { return }
        let wasAtEnd = reachedEnd
        try? accept(result, at: 0)
        if wasAtEnd && canLoadMore { settledLoads += 1 }
    }

    private func start(_ loader: @escaping PageLoader) async {
        resetPages()
        self.loader = loader
        await loadPage(loader: loader)
    }

    private func resetPages() {
        generation = UUID()
        needsRevalidation = false
        items = []
        total = 0
        nextStartIndex = 0
        reachedEnd = false
        errorMessage = nil
        hasLoadedOnce = false
        isLoading = false
    }

    private func loadPage(loader: @escaping PageLoader) async {
        guard !isLoading else { return }
        if hasLoadedOnce && !canLoadMore { return }

        let requestGeneration = UUID()
        generation = requestGeneration
        isLoading = true
        errorMessage = nil
        let requestedStartIndex = nextStartIndex

        do {
            let result = try await loader(requestedStartIndex, pageSize)
            try Task.checkCancellation()
            guard requestGeneration == generation else { return }

            try accept(result, at: requestedStartIndex)
            isLoading = false
            hasLoadedOnce = true
            settledLoads += 1
        } catch {
            guard requestGeneration == generation else { return }
            if error.isCancellation {
                // The task backing this load was cancelled because the view was
                // replaced or briefly went away (during launch the adaptive
                // sidebar/tab shell settles and restarts the task). The SDK
                // reports this as `URLError.cancelled`, not `CancellationError`.
                // Leave the model unloaded — with no visible error and no false
                // "empty" state — so the restarted or next load fetches cleanly.
                // `loadedQuery` deliberately stays set: pages already loaded are
                // still valid, and `hasLoadedOnce` remaining false is what makes
                // an interrupted first load retry.
                isLoading = false
                settledLoads += 1
            } else {
                errorMessage = error.userFacingMessage
                isLoading = false
                hasLoadedOnce = true
                settledLoads += 1
            }
        }
    }

    /// Validate before publishing a replacement or appending a page. The
    /// server cursor advances by the raw count even for overlapping pages.
    private func accept(_ result: BaseItemDtoQueryResult, at start: Int) throws {
        let rows = result.items ?? []
        var known: Set<String> = start == 0 ? [] : Set(items.compactMap(\.id))
        let unique = try rows.filter { item in
            guard let id = item.id else { throw JellyfinError.missingItemIdentifier }
            return known.insert(id).inserted
        }
        nextStartIndex = max(start, result.startIndex ?? start) + rows.count
        total = max(result.totalRecordCount ?? 0, nextStartIndex)
        reachedEnd = rows.isEmpty || (result.totalRecordCount.map { nextStartIndex >= $0 } ?? false)
        if start == 0 {
            items = unique
        } else {
            items.append(contentsOf: unique)
        }
    }
}
