#if !os(tvOS)
import Foundation

/// Inputs for one pass. Copy the manifest's value types on the main actor;
/// derive the collections and search metadata on the writer's task.
struct SpotlightSelection: Sendable {
    typealias Favourites = [SpotlightItem.Kind: [SpotlightItem]]

    let account: String
    /// The signed-in server, so every result can carry the `jellyjams://`
    /// link that opens it.
    let serverId: String
    let favourites: Favourites
    let removals: Set<String>
    private let pins: [PinnedItemsStore.Entry]
    private let entries: [String: DownloadStore.Entry]
    private let playlists: [String: DownloadStore.PlaylistRecord]
    private let artwork: [String: DownloadStore.ArtworkEntry]
    private let artworkDirectory: URL?

    @MainActor
    init(account: String, serverId: String, downloads: DownloadStore?, pins: [PinnedItemsStore.Entry], favourites: Favourites, removals: Set<String>) {
        self.account = account
        self.serverId = serverId
        self.favourites = favourites
        self.removals = removals
        self.pins = pins
        entries = downloads?.entries ?? [:]
        playlists = downloads?.playlists ?? [:]
        artwork = downloads?.artworkEntries ?? [:]
        artworkDirectory = downloads?.artworkDirectory
    }

    func items() -> [SpotlightItem.ID: SpotlightItem] {
        var result: [SpotlightItem.ID: SpotlightItem] = [:]
        for entry in pins {
            let item: BaseItemDto
            switch entry.state {
            case .missing: continue
            case .unresolved: item = BaseItemDto(id: entry.id, name: entry.pin.name, type: entry.pin.kind.itemType)
            case .resolved(let resolved): item = resolved
            }
            if let pin = SpotlightItem(item, account: account), pin.id.kind != .song {
                result[pin.id] = pin
            }
        }
        for (kind, items) in favourites where kind != .song {
            for var item in items where !removals.contains(item.id.itemID) {
                guard item.id.account == account, item.id.kind == kind else { continue }
                item.isFavourite = true
                result[item.id] = item
            }
        }

        func addDownload(_ item: BaseItemDto, artworkKeys: [String]) {
            guard var download = SpotlightItem(item, account: account) else { return }
            if let existing = result[download.id] {
                download.isFavourite = existing.isFavourite
            }
            download.isDownloaded = true
            if let key = artworkKeys.first(where: { artwork[$0] != nil }), let file = artwork[key]?.filename {
                download.thumbnailURL = artworkDirectory?.appending(component: file)
            }
            result[download.id] = download
        }

        for entry in entries.values where entry.track.itemType == .audio {
            addDownload(entry.track, artworkKeys: DownloadStore.artworkKeys(for: entry.track))
        }
        let albums = DownloadStore.downloadedAlbums(in: entries)
        let artists = DownloadStore.downloadedArtists(from: albums, artwork: artwork)
        let savedPlaylists = DownloadStore.downloadedPlaylists(playlists, entries: entries)
        for groups in [albums, artists, savedPlaylists] {
            for group in groups { addDownload(group.item, artworkKeys: group.artworkKeys) }
        }
        // Every result opens as its `jellyjams://` link, so a tap takes the
        // same path as a shared link; a song asks for playback, having no
        // detail page of its own.
        for id in result.keys {
            result[id]?.contentURL = ItemLink(
                serverId: serverId, itemId: id.itemID, startPlayback: id.kind == .song
            ).url
        }
        return result
    }

    /// Use the same server-side filters as Favourites, without populating any
    /// browse pages or expanding collections into tracks. A partial response
    /// must never replace a complete list from an earlier refresh.
    static func loadFavourites(_ kind: SpotlightItem.Kind, account: String, library: LibraryRepository) async throws -> [SpotlightItem] {
        let list: LibraryList
        switch kind {
        case .album: list = .favouriteAlbums
        case .artist: list = .favouriteArtists
        case .playlist: list = .favouritePlaylists
        case .song: return []
        }
        let query = LibraryQuery(list: list)
        var start = 0
        var result: [SpotlightItem] = []
        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            let page = try await library.page(query, startIndex: start, limit: list.pageSize)
            guard let rows = page.items, (page.startIndex ?? start) == start else { throw URLError(.badServerResponse) }
            let before = seen.count
            for item in rows {
                guard let id = item.id.nonEmpty, seen.insert(id.jellyfinID).inserted, item.userData?.isFavorite != false else { continue }
                if let record = SpotlightItem(item, account: account), record.id.kind == kind {
                    result.append(record)
                }
            }
            // A server ignoring the cursor could otherwise send the same
            // full page forever when it also omits the total.
            if !rows.isEmpty, seen.count == before { throw URLError(.badServerResponse) }
            start += rows.count
            if let total = page.totalRecordCount {
                if start >= total { return result }
                if rows.isEmpty { throw URLError(.badServerResponse) }
            } else if rows.count < list.pageSize {
                return result
            }
        }
    }
}
#endif
