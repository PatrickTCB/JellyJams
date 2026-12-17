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
    @ObservationIgnored private var historyRequest = UUID()

    /// A listen on another device only changes the most-played row, not the
    /// pins, new releases or mixtapes.
    func refreshHistory(using library: LibraryRepository) async {
        let request = UUID()
        historyRequest = request
        if let albums = try? await library.mostPlayedAlbums(limit: Self.latestLimit),
           historyRequest == request, !Task.isCancelled {
            latest.topAlbums = albums
        }
    }

    /// Reloads every section, keeping the last good data when a request fails:
    /// a home screen with one stale row is better than a home screen with an
    /// error in the middle of it.
    func reload(using library: LibraryRepository, preferences: PreferencesStore) async {
        recentHeading = RecentMusicHeading.random(excluding: recentHeading)
        async let history: Void = refreshHistory(using: library)
        if let albums = try? await library.latestItems(.albums, limit: Self.latestLimit), !Task.isCancelled {
            latest.recentAlbums = albums
        }
        await history
        guard !Task.isCancelled else { return }
        if let filter = preferences.playlistNameFilter(for: .mixtapePlaylists) {
            if let loaded = try? await library.mixtapes(nameFilter: filter, limit: Self.mixtapeLimit) {
                mixtapes = loaded
            }
        } else {
            mixtapes = []
        }
    }
}
