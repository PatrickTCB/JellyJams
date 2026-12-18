#if os(iOS)
import AppIntents
import MediaPlayer
// MPAppEntityIdentifier lives in MediaPlayer's App Intents overlay, which
// re-exports MediaPlayer itself; the plain framework import does not surface it.
import _MediaPlayer_AppIntents

/// The App Intents entities behind the Now Playing info, for
/// `MPNowPlayingInfoPropertyAppEntityIdentifiers`.
///
/// Associating the playing track — and the album, artists and playlist it
/// belongs to — with the system's Now Playing card gives Siri and Apple
/// Intelligence the context to resolve "this song" and "this album" in
/// requests like "Add this song to my workout playlist". Only identifiers
/// travel: the system rehydrates each entity through its query
/// (``SongQuery``, ``AlbumQuery``, ``ArtistQuery``, ``PlaylistQuery``) when
/// it needs one, exactly as a disambiguation pick does.
enum NowPlayingEntities {
    /// The entities to associate with `item`, given the collection playback
    /// started from (`PlayerController.playbackSource`), when the caller
    /// named one. Every identifier is a server item id the matching query
    /// resolves, so nothing here needs the server to be reachable.
    static func identifiers(for item: BaseItemDto, source: BaseItemDto?) -> [MPAppEntityIdentifier] {
        var identifiers: [EntityIdentifier] = []
        if let id = item.id {
            identifiers.append(EntityIdentifier(for: SongEntity.self, identifier: id))
        }
        if let albumID = item.albumID {
            identifiers.append(EntityIdentifier(for: AlbumEntity.self, identifier: albumID))
        }
        var artistIDs = item.artistNavigationItems.compactMap(\.id)
        // A listen started from an artist page is anchored on that artist even
        // when the track credits others (a compilation, a feature).
        if let source, source.itemType == .musicArtist, let id = source.id, !artistIDs.contains(id) {
            artistIDs.append(id)
        }
        identifiers.append(contentsOf: artistIDs.map { EntityIdentifier(for: ArtistEntity.self, identifier: $0) })
        if let source, source.itemType == .playlist, let id = source.id {
            identifiers.append(EntityIdentifier(for: PlaylistEntity.self, identifier: id))
        }
        return identifiers.compactMap { MPAppEntityIdentifier(entityIdentifier: $0) }
    }
}
#endif