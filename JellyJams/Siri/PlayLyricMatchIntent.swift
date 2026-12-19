#if os(iOS)
import AppIntents
import Foundation

/// Plays the song a remembered lyric line belongs to — the listener says
/// "Play a song based on the lyrics in Jelly Jams", Siri asks for the line,
/// they speak it, and the backend's lyric search names the one song it
/// belongs to.
///
/// This is the explicit face of `/lyric-search`, the way
/// ``PlayDescribedMusicIntent`` is the explicit face of `/text-to-tunes`.
/// Only the best match plays: a remembered line names one song, not a
/// queue — the search screen's Lyric Matches section is the other face of
/// the same endpoint, and it shows a handful instead. Both run
/// ``LyricSearch``; a plain play request replaces whatever is currently
/// playing.
///
/// The phrase is deliberately parameterless. One-step phrases ("Play the
/// song that goes *slot*…") never worked reliably: a phrase slot only
/// generalises on Apple-Intelligence devices, long free-text segmentation
/// is unreliable even there, and the slot is what misrouted ordinary
/// "Play the song/album …" requests into this intent's parameter prompt.
/// An exact phrase plus a required parameter is deterministic on every
/// device — Siri asks for the unfilled parameter before performing — which
/// is the two-step flow above. An invocation that still arrives with no
/// line (a misroute) plays the user's default playback rather than
/// erroring, the same answer a library miss gets everywhere else.
///
/// The backend is optional, and the request needs it: with none configured
/// the intent refuses with ``SiriIntentError/backendUnavailable``, pointing
/// at the settings — exactly like Text to Tunes, and for the same reason:
/// App Shortcut phrases are build-time metadata, the shortcut builder
/// rejects any runtime condition that is not `#available`, and
/// `isDiscoverable` is exported as a compile-time constant from a context
/// that cannot read the app's state. So the shortcut exists on installs
/// without a backend and says so clearly rather than hiding.
struct PlayLyricMatchIntent: AppIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Lyric Match"
    static let description = IntentDescription(
        LocalizedStringResource(
            "Plays the song whose lyrics match a line you remember, with the Jelly Jams Backend. You'll be asked for the line after you invoke it.",
            comment: "Description of the lyric match intent shown in the Shortcuts gallery and Siri suggestion sheets."
        ),
        categoryName: LocalizedStringResource(
            "Audio",
            comment: "Shortcuts gallery category name for Jelly Jams audio intents."
        ),
        searchKeywords: [
            LocalizedStringResource("play lyric match", comment: "Shortcuts search keyword for the lyric match intent."),
            LocalizedStringResource("song that goes", comment: "Shortcuts search keyword for the lyric match intent."),
            LocalizedStringResource("play song by lyrics", comment: "Shortcuts search keyword for the lyric match intent."),
        ]
    )

    // MARK: Parameters

    /// The remembered line, asked for by Siri after the parameterless
    /// phrase invokes the intent. No default: a phrase with no words is
    /// not a request, and Siri asks for the line instead. The free-text
    /// vessel is the one Text to Tunes uses — spoken words need an entity
    /// to arrive in, and this one echoes whatever it is handed, so no line
    /// can fail to resolve.
    @Parameter(title: "Lyric Line")
    var lyrics: MusicDescriptionEntity

    // MARK: Perform

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        guard let client = services.session.client else {
            throw AppIntentError(wrapping: SiriIntentError.notSignedIn)
        }
        try SiriPlayback.requirePlayback(client)
        let phrase = lyrics.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if phrase.isEmpty {
            // No line arrived — a misrouted invocation. Play the user's
            // default rather than erroring, the same answer a library
            // miss gets on every other path.
            _ = try await SiriPlayback.play(
                DefaultPlaybackPlaylist.candidate(setting: services.preferences.defaultPlayback),
                shuffleRequested: false,
                queueLocation: nil,
                player: services.player,
                client: client
            )
            return .result()
        }
        guard let destination = BackendDestination.current() else {
            // Signed in to Jellyfin but no backend address — the feature
            // this request is for does not exist on this install.
            throw AppIntentError(wrapping: SiriIntentError.backendUnavailable)
        }

        do {
            let matches = try await LyricSearch.tracks(
                query: phrase,
                limit: LyricSearch.bestMatchLimit,
                destination: destination,
                client: client
            )
            guard let best = matches.first else {
                throw AppIntentError(wrapping: SiriIntentError.noMatch(phrase))
            }
            services.player.play([best])
        } catch {
            // Whatever went wrong at either end, the listener hears that
            // this line found no song — which is the truth of it.
            throw AppIntentError(wrapping: SiriIntentError.noMatch(phrase))
        }

        return .result()
    }
}
#endif
