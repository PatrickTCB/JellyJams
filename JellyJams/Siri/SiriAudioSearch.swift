#if os(iOS) || os(tvOS)
import Foundation

/// The Jellyfin-side search behind Siri's audio requests.
///
/// Siri delivers either a free-form phrase ("Whiplash by Architects") or
/// separate title and artist fields (from SiriKit's `INMediaSearch`); this
/// maps either onto library queries and ranks the candidates.
/// ``AudioSearchQuery``, ``SongQuery`` and the classic-Siri handler share
/// the pipeline on iOS, and the tvOS activity path shares it too, so every
/// voice path resolves through the same code. Results are schema-free
/// ``SiriCandidate`` values; the iOS schema layer maps them onto its
/// entities at the edge.
enum SiriAudioSearch {

    /// Candidates for a spoken or typed query, best matches first: songs,
    /// then albums, then artists, then playlists.
    ///
    /// When `artist` is supplied separately (as from SiriKit's
    /// `INMediaSearch`), songs and albums are narrowed directly to that
    /// artist via ``targetedSearch(title:artist:client:)`` — avoiding a
    /// round-trip through "Title by Artist" and never falling back to a
    /// different artist's catalogue. Otherwise, a free-form phrase
    /// containing " by " is split on the last occurrence and searched the
    /// same way, falling back to literal searches in case " by " is part
    /// of the title itself.
    static func search(
        matching query: String,
        artist: String? = nil,
        client: JellyfinService
    ) async throws -> [SiriCandidate] {
        let trimmed = normalized(query)
        let explicitArtist = normalized(artist)

        if let explicitArtist {
            let targeted = try await targetedSearch(title: trimmed, artist: explicitArtist, client: client) ?? []
            if trimmed != nil {
                // Both title and artist were supplied explicitly: only return
                // results when a song or album by that artist actually matched,
                // so a miss doesn't play another artist's item of the same name.
                return targeted.contains(where: { $0.kind == .song || $0.kind == .album }) ? targeted : []
            }
            return targeted
        }

        guard let trimmed else { return [] }

        // The request commonly arrives as "Title by Artist". Jellyfin's
        // search is literal, so the full phrase would never match; splitting
        // on the last " by " lets both halves be searched properly. The last
        // occurrence is the separator, so titles containing " by" still
        // resolve.
        if let (titlePart, artistPart) = splitTitleAndArtist(in: trimmed) {
            let targeted = try await targetedSearch(title: titlePart, artist: artistPart, client: client) ?? []
            // A matching artist alone doesn't confirm the split: "by" may be
            // part of the title itself. Only trust it when a song or album
            // matched too.
            if targeted.contains(where: { $0.kind == .song || $0.kind == .album }) {
                return targeted
            }
            // Nothing matched the title-and-artist reading; fall through to a
            // plain search, first with the whole phrase, then title-only, and
            // finally the matching artists if nothing else turned up.
            let general = try await generalSearch(term: trimmed, client: client)
            if !general.isEmpty { return general }
            let titleOnly = try await generalSearch(term: titlePart, client: client)
            if !titleOnly.isEmpty { return titleOnly }
            return targeted
        }

        return try await generalSearch(term: trimmed, client: client)
    }

    /// Candidates of one kind for a request the media type already
    /// qualified ("Play album …", "Play songs by …"). Songs and albums both
    /// narrow to a specific artist when `artist` is supplied or when the
    /// phrase splits on " by "; artists and playlists search their own
    /// corner of the library directly, the way the schema entity queries
    /// do for the Shortcuts pickers.
    static func search(
        kind: SiriCandidate.Kind,
        matching query: String,
        artist: String? = nil,
        client: JellyfinService
    ) async throws -> [SiriCandidate] {
        let trimmed = normalized(query)
        let explicitArtist = normalized(artist)

        switch kind {
        case .song:
            if let explicitArtist {
                return try await targetedSongs(title: trimmed, artist: explicitArtist, client: client)
            }
            guard let trimmed else { return [] }
            if splitTitleAndArtist(in: trimmed) != nil {
                return try await search(matching: trimmed, client: client).filter { $0.kind == .song }
            }
            let result = try await client.getItems(
                includeItemTypes: [.audio], recursive: true, searchTerm: trimmed, limit: 20
            )
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .song, artworkURL: client.artworkURL(for: $0, size: 600)) }
        case .album:
            if let explicitArtist {
                return try await targetedAlbums(title: trimmed, artist: explicitArtist, client: client)
            }
            guard let trimmed else { return [] }
            if splitTitleAndArtist(in: trimmed) != nil {
                return try await search(matching: trimmed, client: client).filter { $0.kind == .album }
            }
            let result = try await client.getItems(
                includeItemTypes: [.musicAlbum], recursive: true, searchTerm: trimmed, limit: 10
            )
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .album, artworkURL: client.artworkURL(for: $0, size: 600)) }
        case .artist:
            guard let term = explicitArtist ?? trimmed else { return [] }
            let result = try await client.getAlbumArtists(searchTerm: term, limit: 10)
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .artist, artworkURL: client.artworkURL(for: $0, size: 600)) }
        case .playlist:
            guard let trimmed else { return [] }
            let result = try await client.getItems(
                includeItemTypes: [.playlist], mediaTypes: [.audio], recursive: true, searchTerm: trimmed, limit: 10
            )
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .playlist, artworkURL: client.artworkURL(for: $0, size: 600)) }
        }
    }

    private static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func splitTitleAndArtist(in phrase: String) -> (title: String, artist: String)? {
        guard let separator = phrase.range(of: " by ", options: [.caseInsensitive, .backwards]),
              separator.lowerBound != phrase.startIndex,
              separator.upperBound != phrase.endIndex else {
            return nil
        }
        let titlePart = phrase[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        let artistPart = phrase[separator.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !titlePart.isEmpty, !artistPart.isEmpty else { return nil }
        return (titlePart, artistPart)
    }

    private static func matchingArtists(
        for artist: String,
        client: JellyfinService
    ) async throws -> (items: [BaseItemDto], ids: [String]) {
        let artists = try await client.getAlbumArtists(searchTerm: artist, limit: 5).items ?? []
        return (artists, artists.compactMap(\.id))
    }

    /// Songs matching an optional title within a specific artist's work.
    private static func targetedSongs(
        title: String?,
        artist: String,
        client: JellyfinService
    ) async throws -> [SiriCandidate] {
        let (_, artistIds) = try await matchingArtists(for: artist, client: client)
        guard !artistIds.isEmpty else { return [] }
        let songItems = try await client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            searchTerm: title,
            artistIds: artistIds,
            limit: 12
        )
        return (songItems.items ?? []).map {
            SiriCandidate(item: $0, kind: .song, artworkURL: client.artworkURL(for: $0, size: 600))
        }
    }

    /// Albums matching an optional title within a specific artist's work.
    private static func targetedAlbums(
        title: String?,
        artist: String,
        client: JellyfinService
    ) async throws -> [SiriCandidate] {
        let (_, artistIds) = try await matchingArtists(for: artist, client: client)
        guard !artistIds.isEmpty else { return [] }
        let albumItems = try await client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            searchTerm: title,
            albumArtistIds: artistIds,
            limit: 6
        )
        return (albumItems.items ?? []).map {
            SiriCandidate(item: $0, kind: .album, artworkURL: client.artworkURL(for: $0, size: 600))
        }
    }

    /// Songs and albums matching an optional title within a specific artist's
    /// work, with the artist itself as a further candidate.
    private static func targetedSearch(
        title: String?,
        artist: String,
        client: JellyfinService
    ) async throws -> [SiriCandidate]? {
        let (artists, artistIds) = try await matchingArtists(for: artist, client: client)
        guard !artistIds.isEmpty else { return nil }

        async let songs = client.getItems(
            includeItemTypes: [.audio],
            recursive: true,
            searchTerm: title,
            artistIds: artistIds,
            limit: 12
        )
        async let albums = client.getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            searchTerm: title,
            albumArtistIds: artistIds,
            limit: 6
        )
        let (songItems, albumItems) = try await (songs, albums)

        let songCandidates: [SiriCandidate] = (songItems.items ?? []).map {
            SiriCandidate(item: $0, kind: .song, artworkURL: client.artworkURL(for: $0, size: 600))
        }
        let albumCandidates: [SiriCandidate] = (albumItems.items ?? []).map {
            SiriCandidate(item: $0, kind: .album, artworkURL: client.artworkURL(for: $0, size: 600))
        }
        let artistCandidates: [SiriCandidate] = artists.map {
            SiriCandidate(item: $0, kind: .artist, artworkURL: client.artworkURL(for: $0, size: 600))
        }
        return songCandidates + albumCandidates + artistCandidates
    }

    /// A literal search across every playable kind, songs first.
    private static func generalSearch(term: String, client: JellyfinService) async throws -> [SiriCandidate] {
        async let songs = client.getItems(
            includeItemTypes: [.audio], recursive: true, searchTerm: term, limit: 20
        )
        async let albums = client.getItems(
            includeItemTypes: [.musicAlbum], recursive: true, searchTerm: term, limit: 10
        )
        async let artists = client.getAlbumArtists(searchTerm: term, limit: 8)
        async let playlists = client.getItems(
            includeItemTypes: [.playlist], mediaTypes: [.audio], recursive: true, searchTerm: term, limit: 5
        )
        let (songItems, albumItems, artistItems, playlistItems) = try await (songs, albums, artists, playlists)

        return (songItems.items ?? []).map { SiriCandidate(item: $0, kind: .song, artworkURL: client.artworkURL(for: $0, size: 600)) }
            + (albumItems.items ?? []).map { SiriCandidate(item: $0, kind: .album, artworkURL: client.artworkURL(for: $0, size: 600)) }
            + (artistItems.items ?? []).map { SiriCandidate(item: $0, kind: .artist, artworkURL: client.artworkURL(for: $0, size: 600)) }
            + (playlistItems.items ?? []).map { SiriCandidate(item: $0, kind: .playlist, artworkURL: client.artworkURL(for: $0, size: 600)) }
    }
}
#endif
