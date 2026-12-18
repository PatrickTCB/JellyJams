#if os(iOS)
import AppIntents
import Foundation

/// Shared library writes for Siri's action intents — ``SiriPlayback``'s
/// sibling for requests that change the library rather than play it: one
/// entity in, one store write out, and the confirmation Siri speaks.
///
/// The writes go through the same stores the UI uses, so a favourite set
/// here fills every heart in the app (and the lock screen's, which follows
/// ``FavouriteStore`` through the player), and a playlist add records its
/// outcome for the root-hosted sensory feedback exactly as a menu tap does.
enum SiriLibraryActions {

    /// Adds the named audio to a playlist, expanding albums and artists to
    /// their tracks the way ``PlaylistSheet`` does. Returns the confirmation.
    @MainActor
    static func add(
        _ entity: AudioEntity,
        to playlist: PlaylistEntity,
        client: JellyfinService,
        playlists: PlaylistStore
    ) async throws -> String {
        // A synthetic playlist — the favourites shuffle, the default-playback
        // sentinel, Text to Tunes — has no server-side counterpart to add to.
        guard let destinationId = playlist.item?.id else {
            throw AppIntentError(wrapping: SiriIntentError.itemUnavailable)
        }
        let ids: [String]
        let subject: String
        switch entity {
        case .song(let song):
            // A lyric-match sentinel names a search, not a track the server
            // holds, so there is nothing to add.
            guard let id = song.item?.id, LyricMatchPlaylist.query(in: id) == nil else {
                throw AppIntentError(wrapping: SiriIntentError.itemUnavailable)
            }
            ids = [id]
            subject = "“\(song.title)”"
        case .album(let album):
            (ids, subject) = try await tracks(of: album.item, client: client)
        case .artist(let artist):
            (ids, subject) = try await tracks(of: artist.item, client: client)
        case .playlist:
            throw AppIntentError(wrapping: SiriIntentError.actionFailed("A playlist can't be added to another playlist."))
        }
        try await performWrite {
            try await playlists.add(itemIds: ids, toPlaylistWithId: destinationId)
        }
        return "Added \(subject) to “\(playlist.title)”."
    }

    /// Sets the listener's feeling about the named audio: a favourite on the
    /// Jellyfin server, a ban on the Jelly Jams Backend, or neither. Returns
    /// the confirmation.
    @MainActor
    static func updateAffinity(
        _ state: AffinityState,
        of entity: AudioEntity,
        client: JellyfinService,
        favourites: FavouriteStore,
        bans: BanStore
    ) async throws -> String {
        let item = try await resolve(entity, client: client)
        guard let id = item.id, LyricMatchPlaylist.query(in: id) == nil else {
            throw AppIntentError(wrapping: SiriIntentError.itemUnavailable)
        }
        switch state {
        case .like:
            let already = favourites.isFavourite(item)
            try await performWrite { try await favourites.setFavourite(item, to: true) }
            return already
                ? "“\(item.displayName)” is already in your favourites."
                : "Added “\(item.displayName)” to your favourites."
        case .dislike:
            // A ban is the app's negative feeling: it keeps the item out of
            // the playlists the backend generates. A playlist has nothing
            // there to ban — the same standing-down ``BanMenu`` observes.
            guard item.itemType != .playlist else {
                throw AppIntentError(wrapping: SiriIntentError.actionFailed("Playlists can't be banned."))
            }
            guard bans.canBan else {
                throw AppIntentError(wrapping: SiriIntentError.backendUnavailable)
            }
            do {
                try await bans.ban(itemIds: [id])
                bans.presentBanOutcome(succeeded: true)
            } catch where error.isCancellation {
                throw error
            } catch {
                bans.presentBanOutcome(succeeded: false)
                throw AppIntentError(wrapping: SiriIntentError.actionFailed(error.userFacingMessage))
            }
            return "Banned “\(item.displayName)” from your generated playlists."
        case .unset:
            try await performWrite { try await favourites.setFavourite(item, to: false) }
            if bans.canBan, item.itemType != .playlist {
                await bans.unban(itemIds: [id])
            }
            return "Cleared your like and ban for “\(item.displayName)”."
        }
    }

    // MARK: - Plumbing

    /// Expands a collection to its track ids, named for the dialog. An empty
    /// collection reads as the same refusal the playlist sheet gives.
    private static func tracks(
        of item: BaseItemDto?,
        client: JellyfinService
    ) async throws -> (ids: [String], subject: String) {
        guard let item else {
            throw AppIntentError(wrapping: SiriIntentError.itemUnavailable)
        }
        let tracks = try await client.tracks(for: item)
        let ids = tracks.compactMap(\.id)
        guard !ids.isEmpty else {
            throw AppIntentError(wrapping: SiriIntentError.actionFailed(
                JellyfinError.emptyCollection(item.displayName).userFacingMessage
            ))
        }
        return (ids, "\(Format.songCount(ids.count)) from “\(item.displayName)”")
    }

    /// The server item an entity stands in for. Entities resolved through the
    /// queries carry their snapshot; one without it is fetched by id, and an
    /// id the server doesn't know reads as unavailable.
    private static func resolve(_ entity: AudioEntity, client: JellyfinService) async throws -> BaseItemDto {
        let item: BaseItemDto?
        let id: String
        switch entity {
        case .song(let song): item = song.item; id = song.id
        case .album(let album): item = album.item; id = album.id
        case .artist(let artist): item = artist.item; id = artist.id
        case .playlist(let playlist): item = playlist.item; id = playlist.id
        }
        if let item { return item }
        guard let fetched = try await client.item(byId: id) else {
            throw AppIntentError(wrapping: SiriIntentError.itemUnavailable)
        }
        return fetched
    }

    /// Runs a store write, translating a refusal into the error Siri speaks.
    /// A cancellation is no failure — the request simply went away.
    @MainActor
    private static func performWrite(_ work: () async throws -> Void) async throws {
        do {
            try await work()
        } catch where error.isCancellation {
            throw error
        } catch {
            throw AppIntentError(wrapping: SiriIntentError.actionFailed(error.userFacingMessage))
        }
    }
}
#endif