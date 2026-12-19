#if os(iOS)
import AppIntents
import Foundation

/// Plays the album at a spoken position in an artist's catalogue, e.g.
/// "Play the third album by Architects in Jelly Jams".
///
/// Albums are sorted by premiere date, newest first — the same ordering as
/// ``PlayLatestAlbumIntent``, whose request this intent also answers ("the
/// latest album by …" parses as position 1) — and the pick clamps to the
/// nearest available end: an artist with only 2 albums asked for their 51st
/// gets their 2nd, as close as the catalogue gets.
///
/// An App Shortcut phrase can only carry *one* parameter (the metadata
/// exporter rejects two), so the ordinal and the artist name arrive
/// together in a single free-text slot — the same echo vessel Text to
/// Tunes and the lyric match use — and ``AlbumOrdinal/parseRequest`` splits
/// them apart at perform time. The slot resolves whatever it is handed,
/// which also means Siri's generalisation can bind all kinds of "Play the
/// … in Jelly Jams" utterances to this phrase; a span that is not an
/// ordinal-album request falls back to the shared library search, so
/// whichever door Siri picked, the request still gets its best-effort
/// answer.
struct PlayNthAlbumIntent: AppIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Nth Album"
    static let description = IntentDescription(
        LocalizedStringResource(
            "Plays the album at a spoken position in an artist's catalogue, newest first — \"the third album by …\", \"the 51st album by …\". A position past the end of the catalogue plays its last album.",
            comment: "Description of the Play Nth Album intent shown in the Shortcuts gallery."
        ),
        categoryName: LocalizedStringResource(
            "Audio",
            comment: "Shortcuts gallery category name for Jelly Jams audio intents."
        ),
        searchKeywords: [
            LocalizedStringResource("play nth album", comment: "Shortcuts search keyword for the Play Nth Album intent."),
            LocalizedStringResource("play album by position", comment: "Shortcuts search keyword for the Play Nth Album intent."),
        ]
    )

    /// The whole request span — "third album by Architects". No default: a
    /// phrase with no words is not a request, and Siri asks for them.
    @Parameter(title: "Request")
    var request: MusicDescriptionEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        guard let client = services.session.client else {
            throw AppIntentError(wrapping: SiriIntentError.notSignedIn)
        }
        let phrase = request.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else {
            throw AppIntentError(wrapping: SiriIntentError.noMatch(request.id))
        }

        if let (position, artistName) = AlbumOrdinal.parseRequest(phrase) {
            guard let artist = try await ArtistQuery().entities(matching: artistName).first else {
                throw AppIntentError(wrapping: SiriIntentError.noMatch(artistName))
            }
            // The fetch stops at the requested position — the pickup clamps
            // to whatever the server actually returned. The cap bounds
            // absurd requests ("millionth") to a sane fetch; no realistic
            // catalogue reaches it, and beyond it the pick still clamps to
            // the last row fetched, which is as close as we can get.
            let result = try await client.getItems(
                includeItemTypes: [.musicAlbum],
                recursive: true,
                sortBy: .premiereDate,
                sortOrder: .descending,
                albumArtistIds: [artist.id],
                limit: min(position, 500)
            )
            guard let item = AlbumOrdinal.pick(from: result.items ?? [], at: position) else {
                throw AppIntentError(wrapping: SiriIntentError.noMatch(artistName))
            }
            let album = AlbumEntity(
                item: item,
                artworkURL: client.artworkURL(for: item, size: 600)
            )
            try await playReplacingQueue(.album(album))
            return .result()
        }

        // Not an ordinal-album request: the shared pipeline's answer to
        // whatever was actually asked for.
        let candidates = try await SiriAudioSearch.search(matching: phrase, client: client)
        guard let best = candidates.first else {
            throw AppIntentError(wrapping: SiriIntentError.noMatch(phrase))
        }
        _ = try await SiriPlayback.play(
            best,
            shuffleRequested: false,
            queueLocation: nil,
            player: services.player,
            client: client
        )
        return .result()
    }
}
#endif
