#if os(iOS) || os(tvOS)
import Foundation

/// The pseudo-playlist handed to Siri for open-ended requests, the successor
/// to handing over ``FavouriteSongsPlaylist`` directly.
///
/// Like the favourites playlist it has no server-side counterpart, and the
/// identifier is what carries the meaning: the system rehydrates entities by
/// id between resolution and playback (and the SiriKit path only ever
/// returns an identifier), so an in-memory marker would be stripped. When
/// the id comes back, ``SiriPlayback`` loads the user's
/// ``DefaultPlaybackSetting`` and plays that instead — which is also what
/// keeps the setting's shuffle/repeat confined to open-ended requests: a
/// named request can never resolve to this id.
///
/// The id now also answers a library miss on every Siri path: a request that
/// matches nothing resolves to this sentinel (in whatever entity shape the
/// path needs — see the shaped builders below) so it completes with the
/// user's default instead of leaving Siri cascading into another intent's
/// parameter prompt.
enum DefaultPlaybackPlaylist {
    static let id = "jellyjams.default-playback"

    static func title(setting: DefaultPlaybackSetting?) -> String {
        setting?.title ?? FavouriteSongsPlaylist.title
    }

    static func candidate(setting: DefaultPlaybackSetting?) -> SiriCandidate {
        SiriCandidate(id: id, kind: .playlist, title: title(setting: setting))
    }

    #if os(iOS)
    static func entity(setting: DefaultPlaybackSetting?) -> PlaylistEntity {
        PlaylistEntity(id: id, title: title(setting: setting))
    }

    /// Song-shaped stand-in for ``SongQuery``: a song-phrase miss resolves
    /// to this so the request still completes, and ``SiriPlayback`` reads
    /// the default back out of the id ahead of the kind switch.
    static func songEntity(setting: DefaultPlaybackSetting?) -> SongEntity {
        SongEntity(
            item: BaseItemDto(id: id, name: title(setting: setting), type: .audio),
            artworkURL: nil
        )
    }

    /// Album-shaped stand-in for ``AlbumQuery``, same contract as
    /// ``songEntity(setting:)``.
    static func albumEntity(setting: DefaultPlaybackSetting?) -> AlbumEntity {
        AlbumEntity(
            item: BaseItemDto(id: id, name: title(setting: setting), type: .musicAlbum),
            artworkURL: nil
        )
    }

    /// Artist-shaped stand-in for ``ArtistQuery``, same contract as
    /// ``songEntity(setting:)``.
    static func artistEntity(setting: DefaultPlaybackSetting?) -> ArtistEntity {
        ArtistEntity(
            item: BaseItemDto(id: id, name: title(setting: setting), type: .musicArtist),
            artworkURL: nil
        )
    }
    #endif
}

/// The favourites shuffle, as a playlist Siri and Shortcuts can pick.
///
/// It has no server-side counterpart: ``SiriPlayback`` recognises the id and
/// plays a shuffle of the user's favourite songs (all songs when nothing is
/// favourited). Encoding this as a real entity means the behaviour survives
/// the system's identifier-based rehydration, which would strip any in-memory
/// marker. Open-ended requests and library misses now resolve through
/// ``DefaultPlaybackPlaylist`` instead; this remains what an unset default
/// plays and an explicit choice in the Shortcuts pickers.
enum FavouriteSongsPlaylist {
    static let id = "jellyjams.favourite-songs"
    static let title = "Favourite Songs"

    static func candidate() -> SiriCandidate {
        SiriCandidate(id: id, kind: .playlist, title: title)
    }

    #if os(iOS)
    static func entity() -> PlaylistEntity {
        PlaylistEntity(id: id)
    }
    #endif
}
#endif
