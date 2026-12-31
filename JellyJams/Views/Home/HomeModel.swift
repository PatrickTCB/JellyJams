import Foundation
import Observation

/// The phrases the Recent Music header rotates through. Adding one to
/// ``options`` is all it takes to expand the rotation.
enum RecentMusicHeading {
    static let options = ["Current Favourites & New Tunage", "Classic Sounds & New Jams", "Familiar Sounds & New Music", "What's Familiar & What's New", "Loved & Latest Music", "Well Worn Albums & Fresh Cuts"]

    /// A heading other than `current` where possible, so consecutive builds of
    /// the home screen don't repeat the same phrase.
    static func random(excluding current: String? = nil) -> String {
        let choices = options.filter { $0 != current }
        return (choices.isEmpty ? options : choices).randomElement() ?? "New Jams"
    }
}

/// Loads the home screen's server-backed sections in one place, so a section
/// added later is a fetch here and a view in ``HomeView``.
@MainActor
@Observable
final class HomeModel {
    struct Latest {
        var recentAlbums: [BaseItemDto] = []
        var topAlbums: [BaseItemDto] = []

        var isEmpty: Bool { recentAlbums.isEmpty && topAlbums.isEmpty }
    }
    #if os(iOS)
    /// How many tiles each Recent Music row asks for.
    static let latestLimit = 5
    /// How many mixtapes the quick links show.
    static let mixtapeLimit = 5
    #else
    /// How many tiles each Recent Music row asks for.
    static let latestLimit = 10
    /// How many mixtapes the quick links show.
    static let mixtapeLimit = 10
    #endif
    
    
    private(set) var latest = Latest()
    private(set) var mixtapes: [BaseItemDto] = []
    private(set) var recentHeading = RecentMusicHeading.random()
    /// Identifies the reload in flight, so only the newest reload publishes:
    /// one superseded mid-flight never writes its answers over the newer
    /// one's. A reload that is merely cancelled still runs its fetches to the
    /// end, so a refresh never abandons a section with stale data in it.
    @ObservationIgnored private var reloadRequest = UUID()

    /// Reloads every section — recent albums, frequently played albums and
    /// the mixtape quick links — fetching them concurrently, and keeping the
    /// last good data for any request that fails: a home screen with one stale
    /// row is better than a home screen with an error in the middle of it.
    func reload(using library: LibraryRepository, preferences: PreferencesStore) async {
        let request = UUID()
        reloadRequest = request
        recentHeading = RecentMusicHeading.random(excluding: recentHeading)
        let filter = preferences.playlistNameFilter(for: .mixtapePlaylists)
        async let recent: [BaseItemDto]? = try? await library.latestItems(.albums, limit: Self.latestLimit)
        async let top: [BaseItemDto]? = try? await library.mostPlayedAlbums(limit: Self.latestLimit)
        async let tapes: [BaseItemDto]? = Self.mixtapes(nameFilter: filter, library: library)
        let (recentAlbums, topAlbums, loadedMixtapes) = await (recent, top, tapes)
        guard reloadRequest == request else { return }
        if let recentAlbums { latest.recentAlbums = recentAlbums }
        if let topAlbums { latest.topAlbums = topAlbums }
        if filter == nil {
            mixtapes = []
        } else if let loadedMixtapes {
            mixtapes = loadedMixtapes
        }
    }

    /// One section of a reload: the mixtape quick links, or nil when there is
    /// no backend rule to split the playlists on — the caller then clears the
    /// section — or when the request failed, in which case the caller keeps
    /// the last good list.
    private static func mixtapes(
        nameFilter: PlaylistNameFilter?,
        library: LibraryRepository
    ) async -> [BaseItemDto]? {
        guard let nameFilter else { return nil }
        return try? await library.mixtapes(nameFilter: nameFilter, limit: Self.mixtapeLimit)
    }
}
