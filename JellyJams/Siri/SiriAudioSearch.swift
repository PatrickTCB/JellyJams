#if os(iOS) || os(tvOS)
import Foundation

/// The Jellyfin-side search behind Siri's audio requests.
///
/// Siri delivers a free-form phrase ("Whiplash by Architects"); this maps it
/// onto library queries and ranks the candidates. ``AudioSearchQuery``,
/// ``SongQuery`` and the classic-Siri handler share the pipeline on iOS, and
/// the tvOS activity path shares it too, so every voice path resolves
/// through the same code. Results are schema-free ``SiriCandidate`` values;
/// the iOS schema layer maps them onto its entities at the edge.
enum SiriAudioSearch {

    /// Candidates for a spoken or typed query, best matches first: songs,
    /// then albums, then artists, then playlists.
    static func search(matching query: String, client: JellyfinService) async throws -> [SiriCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // The request commonly arrives as "Title by Artist". Jellyfin's
        // search is literal, so the full phrase would never match; splitting
        // on the last " by " lets both halves be searched properly. The last
        // occurrence is the separator, so titles containing " by" still
        // resolve.
        if let separator = trimmed.range(of: " by ", options: [.caseInsensitive, .backwards]),
           separator.lowerBound != trimmed.startIndex,
           separator.upperBound != trimmed.endIndex {
            let titlePart = trimmed[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
            let artistPart = trimmed[separator.upperBound...].trimmingCharacters(in: .whitespaces)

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
    /// qualified ("Play album …", "Play songs by …"). Songs keep the mixed
    /// search's "Title by Artist" split; the other kinds search their own
    /// corner of the library directly, the way the schema entity queries
    /// do for the Shortcuts pickers.
    static func search(
        kind: SiriCandidate.Kind,
        matching query: String,
        client: JellyfinService
    ) async throws -> [SiriCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        switch kind {
        case .song:
            return try await search(matching: trimmed, client: client).filter { $0.kind == .song }
        case .album:
            let result = try await client.getItems(
                includeItemTypes: [.musicAlbum], recursive: true, searchTerm: trimmed, limit: 10
            )
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .album, artworkURL: client.artworkURL(for: $0, size: 600)) }
        case .artist:
            let result = try await client.getAlbumArtists(searchTerm: trimmed, limit: 10)
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .artist, artworkURL: client.artworkURL(for: $0, size: 600)) }
        case .playlist:
            let result = try await client.getItems(
                includeItemTypes: [.playlist], mediaTypes: [.audio], recursive: true, searchTerm: trimmed, limit: 10
            )
            return (result.items ?? []).map { SiriCandidate(item: $0, kind: .playlist, artworkURL: client.artworkURL(for: $0, size: 600)) }
        }
    }

    /// Songs and albums matching a title within a specific artist's work,
    /// with the artist itself as a further candidate.
    private static func targetedSearch(
        title: String,
        artist: String,
        client: JellyfinService
    ) async throws -> [SiriCandidate]? {
        let artists = try await client.getAlbumArtists(searchTerm: artist, limit: 5).items ?? []
        let artistIds = artists.compactMap(\.id)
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
