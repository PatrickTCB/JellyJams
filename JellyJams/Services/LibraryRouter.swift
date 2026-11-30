import Foundation
import Observation

/// Routes an "open this library item" request that arrives from outside the
/// browsing stacks — today a Handoff continuation — to the section that can
/// show it.
///
/// Each library column owns its own ``LibraryNavigator`` as view state, so a
/// request cannot simply push onto a stack from here. Instead the shell watches
/// ``request``, selects the matching tab, and hands the request to that tab's
/// ``LibraryNavigationStack``, which pushes it and calls ``consume(_:)``. The
/// request's identity makes consumption once-only: clearing it fires the
/// watchers again with nil, which they ignore.
@MainActor
@Observable
final class LibraryRouter {
    /// One open request. The identity distinguishes successive requests for
    /// the same item, so each is pushed exactly once.
    struct Request: Identifiable {
        let id = UUID()
        let item: BaseItemDto
    }

    private(set) var request: Request?

    /// Asks the library to open `item`. Ignored when it carries no identifier
    /// to resolve or is not a kind the library can open.
    func open(_ item: BaseItemDto) {
        guard item.id != nil, Self.section(for: item) != nil else { return }
        request = Request(item: item)
    }

    /// Clears the request once the targeted stack has pushed it. A request
    /// already replaced by a newer one is left alone.
    func consume(_ request: Request) {
        if self.request?.id == request.id {
            self.request = nil
        }
    }

    /// The browsing section that opens an item, or nil for a kind with no
    /// detail screen. Mixtapes are playlists, so they open in Playlists.
    static func section(for item: BaseItemDto) -> LibrarySection? {
        switch item.itemType {
        case .musicAlbum: .albums
        case .musicArtist: .artists
        case .playlist: .playlists
        default: nil
        }
    }
}
