import Foundation
import JellyfinAPI

typealias BaseItemDto = JellyfinAPI.BaseItemDto
typealias NameIDPair = JellyfinAPI.NameIDPair
typealias BaseItemDtoQueryResult = JellyfinAPI.BaseItemDtoQueryResult
typealias LyricDto = JellyfinAPI.LyricDto
typealias LyricLine = JellyfinAPI.LyricLine
typealias ItemType = JellyfinAPI.BaseItemKind
typealias ItemFilter = JellyfinAPI.ItemFilter
typealias SortOrder = JellyfinAPI.SortOrder
typealias RepeatMode = JellyfinAPI.RepeatMode
typealias PlaybackStateInfo = JellyfinAPI.PlaybackStateInfo
typealias PlaybackStopInfo = JellyfinAPI.PlaybackStopInfo

extension JellyfinAPI.BaseItemDto {
    var itemType: ItemType? { type }

    var displayName: String {
        guard let name, !name.isEmpty else { return "Unknown" }
        return name
    }

    var isFavorite: Bool { userData?.isFavorite ?? false }

    /// Whether the server has lyrics for this item — its `HasLyrics` flag.
    /// The now playing screen's lyrics button and a song's "View Lyrics"
    /// menu item are enabled only for items that have them, and
    /// ``LibraryRepository/lyrics(for:)`` doesn't ask `/Audio/{itemId}/Lyrics`
    /// about items that don't.
    var supportsLyrics: Bool { hasLyrics == true }

    var runtime: Duration? {
        guard let runTimeTicks else { return nil }
        return .seconds(Double(runTimeTicks) / Double(Ticks.perSecond))
    }

    var runtimeSeconds: Double? { Ticks.seconds(fromTicks: runTimeTicks) }

    /// The loudness normalization gain for this item, in dB — the server's
    /// playback normalisation for the track, falling back to its album when
    /// the track carries none. `0` means no normalization, which is also what
    /// an item with neither gain reports.
    var loudnessNormalizationGain: Double {
        Double(normalizationGain ?? albumNormalizationGain ?? 0)
    }

    var subtitleArtist: String? {
        if let artists, !artists.isEmpty { return artists.joined(separator: ", ") }
        if let albumArtist, !albumArtist.isEmpty { return albumArtist }
        return nil
    }
    
    var subtitleAlbumArtist: String? {
        if let albumArtist, !albumArtist.isEmpty { return albumArtist }
        if let artists, !artists.isEmpty { return artists.joined(separator: ", ") }
        return nil
    }

    /// The sort key behind the Downloads "Album Artist (Track Order)" option:
    /// album artist, then album, then disc and track number, flattened into
    /// one string. Numbers are zero-padded and missing ones sink as `999`, so
    /// plain string comparison matches numeric order — and each album's
    /// tracks stay together, in order.
    var albumArtistSort: String {
        let artist: String
        if let albumArtist, !albumArtist.isEmpty {
            artist = albumArtist
        } else if let first = artists?.first, !first.isEmpty {
            artist = first
        } else {
            artist = ""
        }

        func padded(_ number: Int?) -> String {
            number.map { String(format: "%03d", $0) } ?? "999"
        }

        return [artist, album ?? "", padded(parentIndexNumber), padded(indexNumber)]
            .joined(separator: " - ")
    }

    var primaryImageTag: String? {
        imageTags?[JellyfinAPI.ImageType.primary.rawValue]
    }

    var mediaSourceID: String? {
        mediaSources?.first?.id
    }

    /// A static stream delivers the original bytes: a bitrate hint alone
    /// cannot make a lossless file smaller. Prefer an existing rendition that
    /// fits, and leave unrated tracks to the player's best-effort bandwidth cap.
    func mediaSourceID(withinBitrateLimit limit: Int?) throws -> String? {
        guard let limit else { return mediaSourceID }
        let sources = mediaSources ?? []
        let bitrate = sources.first?.audioBitrate ?? mediaStreams?.first { $0.type == .audio }?.bitRate
        if let bitrate, bitrate > 0, bitrate <= limit { return mediaSourceID }
        for source in sources.dropFirst() {
            if let id = source.id, let bitrate = source.audioBitrate, bitrate <= limit { return id }
        }
        if let bitrate, bitrate > limit { throw JellyfinError.remoteBitrateExceeded }
        return mediaSourceID
    }

    /// A minimal artist item that can be pushed to open this item's artist
    /// page: an album's first album artist, a song's first track artist. The
    /// id is what routing loads by, so a stub carries a full page (see
    /// ``AlbumDetailView``). `nil` when no artist carries an id to route on.
    var artistNavigationItem: BaseItemDto? {
        guard let pair = itemType == .musicAlbum ? albumArtists?.first : artistItems?.first,
              let id = pair.id
        else { return nil }
        return BaseItemDto(id: id, name: pair.name, type: .musicArtist)
    }

    /// One minimal artist item per artist on this item, in order — a song
    /// with several artists yields one entry each, so a menu can offer a
    /// button per artist. Artists without an id to route on are dropped,
    /// as is any repeat of an id already offered. See
    /// ``artistNavigationItem`` for the first-artist form.
    var artistNavigationItems: [BaseItemDto] {
        let pairs = itemType == .musicAlbum ? albumArtists : artistItems
        var seen = Set<String>()
        return (pairs ?? []).compactMap { pair in
            guard let id = pair.id, seen.insert(id).inserted else { return nil }
            return BaseItemDto(id: id, name: pair.name, type: .musicArtist)
        }
    }

    /// A minimal album item that can be pushed to open the album this song
    /// belongs to, or `nil` for anything without an album id.
    var albumNavigationItem: BaseItemDto? {
        guard let id = albumID else { return nil }
        return BaseItemDto(id: id, name: album, type: .musicAlbum)
    }
}

private extension JellyfinAPI.MediaSourceInfo {
    var audioBitrate: Int? {
        if let bitrate, bitrate > 0 { return bitrate }
        if let rate = mediaStreams?.first(where: { $0.type == .audio })?.bitRate, rate > 0 { return rate }
        return nil
    }
}
