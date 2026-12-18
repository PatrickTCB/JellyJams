#if !os(tvOS)
import CoreSpotlight
import Foundation

/// The system index is the only persistent copy of search results. Read
/// just ids, favourite membership and versions when resuming a session.
enum IndexedSpotlightItem: Sendable {
    case stored(favourite: Bool, version: String?)
    case current(SpotlightItem)

    var isFavourite: Bool {
        switch self {
        case .stored(let favourite, _): favourite
        case .current(let item): item.isFavourite
        }
    }

    func matches(_ item: SpotlightItem) -> Bool {
        switch self {
        case .stored(_, let version): version != nil && version == item.version
        case .current(let previous): previous == item
        }
    }
}

typealias SpotlightInventory = [SpotlightItem.ID: IndexedSpotlightItem]

protocol SpotlightIndex: Sendable {
    func inventory() async throws -> SpotlightInventory
    func index(_ items: [SpotlightItem]) async throws
    func delete(_ ids: Set<SpotlightItem.ID>) async throws
    func clear() async throws
}

actor SystemSpotlightIndex: SpotlightIndex {
    private let store: CSSearchableIndex

    init(delegate: any CSSearchableIndexDelegate) {
        let index = CSSearchableIndex(name: "Music")
        index.indexDelegate = delegate
        store = index
    }

    func inventory() async throws -> SpotlightInventory {
        let context = CSSearchQueryContext()
        context.fetchAttributes = ["domainIdentifier", "version"]
        let query = CSSearchQuery(queryString: "domainIdentifier == \"\(SpotlightItem.domain)*\"", queryContext: context)
        var result = SpotlightInventory()
        for try await match in query.results {
            guard let id = SpotlightItem.ID(identifier: match.item.uniqueIdentifier) else { continue }
            result[id] = .stored(
                favourite: match.item.domainIdentifier == SpotlightItem.favouritesDomain,
                version: match.item.attributeSet.version
            )
        }
        return result
    }

    func index(_ items: [SpotlightItem]) async throws {
        // Bound the number of Core Spotlight objects alive at once for a
        // large Downloads folder. A normal edit writes just the changed items.
        for start in stride(from: 0, to: items.count, by: 250) {
            try Task.checkCancellation()
            let batch = items[start...].prefix(250).map { $0.searchableItem() }
            try await store.indexSearchableItems(batch)
        }
    }

    func delete(_ ids: Set<SpotlightItem.ID>) async throws {
        try await store.deleteSearchableItems(withIdentifiers: ids.map(\.identifier))
    }

    func clear() async throws {
        try await store.deleteSearchableItems(withDomainIdentifiers: [SpotlightItem.domain])
    }
}

/// One writer processes successive snapshots in order, including sign-out.
/// Only a successful write advances the comparison with the next snapshot.
struct SpotlightWriter {
    let index: any SpotlightIndex
    private var inventory: SpotlightInventory?

    init(index: any SpotlightIndex) {
        self.index = index
    }

    /// A nil set means Spotlight requested a full rebuild.
    @concurrent
    mutating func update(_ selection: SpotlightSelection?, reindex: Set<SpotlightItem.ID>? = []) async throws {
        guard let selection else {
            inventory = nil
            try await index.clear()
            inventory = [:]
            return
        }

        func needsReindex(_ id: SpotlightItem.ID) -> Bool { reindex?.contains(id) ?? true }

        if inventory == nil { inventory = try await index.inventory() }
        let known = inventory ?? [:]
        var items = selection.items()
        var next: SpotlightInventory = [:]
        var removed: Set<SpotlightItem.ID> = []
        // Until a complete answer arrives for a kind, leave its old entries
        // alone. A confirmed unfavourite or an account switch still wins.
        for (id, previous) in known {
            if id.account == selection.account, previous.isFavourite,
               selection.favourites[id.kind] == nil, !selection.removals.contains(id.itemID) {
                items[id]?.isFavourite = true
                // If Spotlight lost this item while offline, force an insert
                // as soon as Jellyfin can supply its metadata again.
                next[id] = needsReindex(id) ? .stored(favourite: true, version: nil) : previous
            } else if items[id] == nil {
                removed.insert(id)
            }
        }
        var changed: [SpotlightItem] = []
        for (id, item) in items {
            if needsReindex(id) || known[id]?.matches(item) != true {
                changed.append(item)
            }
            next[id] = .current(item)
        }
        do {
            if !removed.isEmpty { try await index.delete(removed) }
            if !changed.isEmpty { try await index.index(changed) }
            inventory = next
        } catch {
            // Earlier batches may have landed. Reconcile all attempted ids
            // with the latest selection on the next pass.
            for id in removed { inventory?[id] = .stored(favourite: false, version: nil) }
            for item in changed { inventory?[item.id] = .stored(favourite: item.isFavourite, version: nil) }
            throw error
        }
    }
}
#endif
