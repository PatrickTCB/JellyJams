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
/// A Spotlight result opens as an ordinary link: the index carries each
/// item's URL, and a result the system delivers as a user activity rather
/// than by opening that URL is routed through ``handle(_:)`` too, so both
/// deliveries share one path. What is on disk opens from disk — a downloaded
/// song plays its saved file and a downloaded collection opens its offline
/// detail — which is also what keeps a result working with no server.
///
/// A navigation is staged rather than pushed here, in two halves that
/// consume separate signals: the shell switches to the tab hosting the
/// item's section on ``navigationRequest``, and the stack hosting that
/// section pushes the item on ``pendingNavigation`` once it is on screen —
/// a path appended before its stack exists can be ignored by
/// `NavigationStack`. Playback needs no such hand-off — it goes through the
/// playback router's surface, the same way every other play action does, so
/// a monitored remote session is commanded rather than ditched.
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

    /// The item a link asked to open, waiting for the stack hosting its
    /// section to push it. Cleared by ``completePendingNavigation()`` once
    /// pushed; until then it stays staged, so a stack that appears later
    /// still pushes it.
    private(set) var pendingNavigation: PendingNavigation?
    /// The latest request, for the shell's tab switch. Cleared by
    /// ``completeNavigationRequest()`` once the shell has switched —
    /// independently of the push, so a stack clearing ``pendingNavigation``
    /// can never race the shell out of its switch.
    private(set) var navigationRequest: PendingNavigation?
    private(set) var errorMessage: String?

    /// The message for an item the server won't show this user — deleted,
    /// mistyped, or owned by someone else (a private playlist answers the
    /// same 404 as a missing item, so the two are indistinguishable by
    /// design).
    static let itemUnavailableMessage = "Item not found, or you don't have access to it."

    private let session: SessionStore
    private let playbackRouter: PlaybackRouter
    /// What is on disk, so a link to a downloaded item opens it without a
    /// server. Nil in tests that only exercise the server path.
    private let downloads: DownloadStore?
    /// The open under way, so a newer link cancels it rather than racing it
    /// to the same state.
    @ObservationIgnored private var openTask: Task<Void, Never>?

    init(session: SessionStore, playbackRouter: PlaybackRouter, downloads: DownloadStore? = nil) {
        self.session = session
        self.playbackRouter = playbackRouter
        self.downloads = downloads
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
    /// A Spotlight result belongs to a single account, which its identifier
    /// carries; the open itself is the item's `jellyjams://` link, routed
    /// through ``handle(_:)`` like any other. The index stores that URL on
    /// every result, so a tap the system delivers by opening the URL and a
    /// tap it delivers as this activity behave identically. Songs carry
    /// `startplayback` — they have no detail page, and their indexed URL
    /// asks for playback.
    @discardableResult
    func handleSpotlight(_ activity: NSUserActivity) -> Bool {
        guard activity.activityType == CSSearchableItemActionType,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let id = SpotlightItem.ID(identifier: identifier),
              let user = session.currentUser, session.client != nil,
              id.account == SpotlightItem.ID.account(for: user) else { return false }
        guard let url = ItemLink(
            serverId: user.serverId, itemId: id.itemID, startPlayback: id.kind == .song
        ).url else { return false }
        handle(url)
        return true
    }
    #endif

    /// Called by the stack that pushed ``pendingNavigation``.
    func completePendingNavigation() {
        pendingNavigation = nil
    }

    /// Called by the shell once it has switched to ``navigationRequest``'s
    /// tab. Clearing here (rather than leaving the last request staged)
    /// means every new request is a fresh change the shell observes.
    func completeNavigationRequest() {
        navigationRequest = nil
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
        navigationRequest = nil
        errorMessage = nil
    }

    /// Stages a navigation for both consumers: the shell switches tab on
    /// ``navigationRequest``, the stack hosting the section pushes on
    /// ``pendingNavigation``.
    private func stage(_ navigation: PendingNavigation) {
        pendingNavigation = navigation
        navigationRequest = navigation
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

        // What is on disk opens from disk, with no server round trip: a
        // downloaded song plays its saved file, a downloaded collection opens
        // its offline detail. This is also what keeps a Spotlight result
        // working offline, now that results open as ordinary links. An item
        // that is not downloaded falls through to the server, as a shared
        // link always has.
        if session.canDownload, let downloads {
            if link.startPlayback, let track = downloads.downloadedTrack(itemID: link.itemId) {
                playbackRouter.surface.play([track])
                return
            }
            if !link.startPlayback, let group = downloads.downloadedGroup(itemID: link.itemId) {
                stage(PendingNavigation(
                    section: .downloads, item: group.item, download: DownloadedGroupRef(group)
                ))
                return
            }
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

    /// Stages the item for the shell to switch to its section's tab and the
    /// stack hosting that section to push. A song opens its album — the stub
    /// carries the id the album page loads by, the same way every other
    /// pushed stub does (see ``BaseItemDto/albumNavigationItem``). Also the
    /// entry point for in-app navigations (``PlayerView``), which pass an
    /// item already in hand rather than a link to resolve.
    func navigate(to item: BaseItemDto) {
        switch item.itemType {
        case .audio:
            guard let album = item.albumNavigationItem else {
                errorMessage = "This song has no album to open."
                return
            }
            stage(PendingNavigation(section: .albums, item: album))
        case .musicAlbum:
            stage(PendingNavigation(section: .albums, item: item))
        case .musicArtist:
            stage(PendingNavigation(section: .artists, item: item))
        case .playlist:
            stage(PendingNavigation(section: .playlists, item: item))
        default:
            errorMessage = "Jelly Jams can’t open this kind of library item."
        }
    }
}
