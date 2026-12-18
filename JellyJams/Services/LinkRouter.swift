import Foundation
import Observation
#if !os(tvOS)
import CoreSpotlight
#endif

/// Opens `jellyjams://` links (see ``ItemLink``) and Spotlight results:
/// play the named item, or navigate to it. Owned by ``AppServices``;
/// the signed-in session is checked at open time, so
/// a link that arrives while signed out reports that rather than vanishing.
/// In-app jumps to a library page (``PlayerView``'s artwork and artist
/// credit) stage through ``navigate(to:)`` directly, with no link to resolve.
///
/// A navigation is staged as ``pendingNavigation`` rather than pushed here:
/// each library tab owns its own ``LibraryNavigator``, so the shell switches
/// to the tab hosting the item's section and that tab's
/// ``LibraryNavigationStack`` takes the item from there. Playback needs no
/// such hand-off — it goes through the playback router's surface, the same
/// way every other play action does, so a monitored remote session is
/// commanded rather than ditched.
@MainActor
@Observable
final class LinkRouter {
    /// A resolved item waiting to be pushed, and the library section whose
    /// tab should host it. Songs arrive as their album's stub — the library
    /// has no song page, and the album is where a song is browsed.
    struct PendingNavigation: Equatable {
        let section: LibrarySection
        let item: BaseItemDto
        var download: DownloadedGroupRef?
    }

    /// The item a link asked to open, waiting for its section's stack to
    /// push it. Cleared by ``completePendingNavigation()`` once taken.
    private(set) var pendingNavigation: PendingNavigation?
    private(set) var errorMessage: String?

    /// The message for an item the server won't show this user — deleted,
    /// mistyped, or owned by someone else (a private playlist answers the
    /// same 404 as a missing item, so the two are indistinguishable by
    /// design).
    static let itemUnavailableMessage = "Item not found, or you don't have access to it."

    private let session: SessionStore
    private let playbackRouter: PlaybackRouter
    /// The open under way, so a newer link cancels it rather than racing it
    /// to the same state.
    @ObservationIgnored private var openTask: Task<Void, Never>?

    init(session: SessionStore, playbackRouter: PlaybackRouter) {
        self.session = session
        self.playbackRouter = playbackRouter
    }

    /// Takes a delivered URL. Anything that isn't a well-formed link is
    /// ignored — the system only delivers registered schemes, so a malformed
    /// one is a broken link, not a user error worth an alert.
    func handle(_ url: URL) {
        guard let link = ItemLink(url: url) else { return }
        openTask?.cancel()
        openTask = Task { await open(link) }
    }

    #if !os(tvOS)
    /// A Spotlight result belongs to a single account. Songs have no detail
    /// page, so selecting one plays the saved track. A downloaded collection
    /// opens its offline detail, even on a cold launch before the first ping.
    @discardableResult
    func handleSpotlight(_ activity: NSUserActivity, downloads: DownloadStore) -> Bool {
        guard activity.activityType == CSSearchableItemActionType,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let id = SpotlightItem.ID(identifier: identifier),
              let user = session.currentUser, let client = session.client,
              id.account == SpotlightItem.ID.account(for: user) else { return false }

        openTask?.cancel()
        if id.kind == .song {
            guard session.canDownload, let track = downloads.downloadedTrack(id: id.itemID)
                ?? downloads.entries.values.first(where: { $0.track.id?.jellyfinID == id.itemID })?.track else {
                errorMessage = Self.itemUnavailableMessage
                return true
            }
            playbackRouter.surface.play([track])
        } else if session.canDownload, let kind = id.kind.groupKind,
                  let group = downloads.groups(kind: kind).first(where: { $0.id.jellyfinID == id.itemID }) {
            pendingNavigation = PendingNavigation(section: .downloads, item: group.item, download: DownloadedGroupRef(group))
        } else {
            let link = ItemLink(serverId: user.serverId, itemId: id.itemID)
            openTask = Task {
                guard session.client === client else { return }
                await open(link)
            }
        }
        return true
    }
    #endif

    /// Called by the stack that pushed ``pendingNavigation``.
    func completePendingNavigation() {
        pendingNavigation = nil
    }

    func dismissError() {
        errorMessage = nil
    }

    /// A result can arrive before a window exists to consume it. It must
    /// never be pushed into a later account's navigation stack.
    func reset() {
        openTask?.cancel()
        openTask = nil
        pendingNavigation = nil
        errorMessage = nil
    }

    private func open(_ link: ItemLink) async {
        guard !Task.isCancelled else { return }
        guard let user = session.currentUser, let client = session.client else {
            errorMessage = "You need to be signed in to open this link."
            return
        }
        guard user.serverId == link.serverId else {
            errorMessage = "This link is for a different server than the one you're signed in to."
            return
        }

        do {
            let resolved = try await client.item(byId: link.itemId)
            guard !Task.isCancelled, session.client === client else { return }
            guard let item = resolved else {
                errorMessage = Self.itemUnavailableMessage
                return
            }
            if link.startPlayback && !client.policy.isBrowseOnly {
                try await play(item, client: client)
            } else {
                navigate(to: item)
            }
        } catch {
            guard !error.isCancellation, !Task.isCancelled, session.client === client else { return }
            errorMessage = error.userFacingMessage
        }
    }

    /// Plays the item the way the app's other external play requests do
    /// (Siri): a song plays alone, albums and playlists play from their first
    /// track, and an artist shuffles their catalogue.
    private func play(_ item: BaseItemDto, client: JellyfinService) async throws {
        if item.itemType == .audio {
            playbackRouter.surface.play([item])
            return
        }
        let tracks = try await client.tracks(for: item)
        guard !Task.isCancelled else { return }
        guard !tracks.isEmpty else {
            throw JellyfinError.emptyCollection(item.displayName)
        }
        playbackRouter.surface.play(tracks, shuffled: item.itemType == .musicArtist, source: item)
    }

    /// Stages the item for its section's stack. A song opens its album —
    /// the stub carries the id the album page loads by, the same way every
    /// other pushed stub does (see ``BaseItemDto/albumNavigationItem``).
    /// Also the entry point for in-app navigations (``PlayerView``), which
    /// pass an item already in hand rather than a link to resolve.
    func navigate(to item: BaseItemDto) {
        switch item.itemType {
        case .audio:
            guard let album = item.albumNavigationItem else {
                errorMessage = "This song has no album to open."
                return
            }
            pendingNavigation = PendingNavigation(section: .albums, item: album)
        case .musicAlbum:
            pendingNavigation = PendingNavigation(section: .albums, item: item)
        case .musicArtist:
            pendingNavigation = PendingNavigation(section: .artists, item: item)
        case .playlist:
            pendingNavigation = PendingNavigation(section: .playlists, item: item)
        default:
            errorMessage = "Jelly Jams can’t open this kind of library item."
        }
    }
}
