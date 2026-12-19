#if os(iOS)
import AppIntents

/// Registers Jelly Jams' App Shortcuts: the spoken phrases Siri listens for
/// when playing a named item, and what puts Jelly Jams in the list of apps
/// Siri offers for audio playback requests.
///
/// Phrases are *examples*, not a whitelist: Siri/Apple Intelligence
/// generalise over the handful given here, so a few well-chosen examples
/// cover far more than the words on the page.
///
/// Open-ended requests like "Play some music in Jelly Jams" bind to
/// ``PlayDefaultMusicIntent``, which takes no parameters and starts the
/// user's default playback immediately on every device — including ones
/// without Apple Intelligence, where the audio schema's free-form routing
/// isn't available.
///
/// Free-text descriptions of music — nothing the library is asked to name —
/// bind to ``PlayDescribedMusicIntent``, the explicit route to the backend's
/// Text to Tunes. The same pipeline also answers schema and classic-Siri
/// requests the library cannot match, through the ``TextToTunesPlaylist``
/// fallback.
///
/// A remembered lyric line — "Play the song that goes …" — binds to
/// ``PlayLyricMatchIntent``, which plays the one song the backend's lyric
/// search matches best. Siri does not always pick that phrase, though:
/// the same words fit the plain song phrases and the SiriKit Media
/// domain, so every path that receives them recognises the lyric markers
/// and resolves them to the ``LyricMatchPlaylist`` sentinel instead of a
/// library miss — whichever door Siri picks leads to the same search.
///
/// ``PlayAudioIntent`` carries the schema-backed request and deliberately has
/// no phrases: its `audioEntity` is a `@UnionValue`, which phrases cannot
/// interpolate, so a phrase would leave the parameter unfilled and make Siri
/// ask what to play. Siri's schema routing fills it instead.
/// ``AddAudioToPlaylistIntent`` and ``UpdateAudioAffinityIntent`` stand on the
/// same footing: schema routing fills their union parameters from the Now
/// Playing context (see ``NowPlayingEntities``), which is what lets "Add this
/// song to my workout playlist" and "Love this song" name what is playing
/// without a spoken placeholder.
///
/// The ``PlaySongIntent`` family has concrete `AppEntity` parameters, which
/// lets the phrases carry a spoken placeholder ("Play my playlist Top 40 in
/// Jelly Jams"). A placeholder matches only the values the entity's
/// `suggestedEntities()` offered when the system last fetched them, so
/// ``AppServices`` calls `updateAppShortcutParameters()` whenever someone
/// signs in.
///
/// The application name token is spelled explicitly
/// (`AppShortcutPhraseToken.applicationName`) because the `\.applicationName`
/// sugar fails to type-check after a parameter interpolation on the current
/// toolchain.
struct JellyJamsShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {

         // Open / generic play with nothing named: parameterless, so the
         // phrase runs straight into the default playback resolution.
        AppShortcut(
            intent: PlayDefaultMusicIntent(),
            phrases: [
                 "Play music in \(AppShortcutPhraseToken.applicationName)",
                 "Play some music in \(AppShortcutPhraseToken.applicationName)",
                 "Rock some jams in \(AppShortcutPhraseToken.applicationName)",
                 "Play some tunes using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Play Music",
            systemImageName: "play.circle.fill"
         )

         // Open-ended Text to Tunes: a free-text description goes to the
         // backend rather than the library, so the placeholder takes any
         // spoken words — the phrases here are not anchored to a named item.
         // `MusicDescriptionEntity` echoes what it is handed, which is what
         // lets the phrases interpolate open-ended text.
         // Phrases are build-time metadata that cannot be conditioned on a
         // configured backend — the intent itself is what refuses without
         // one, see ``PlayDescribedMusicIntent``.
        AppShortcut(
            intent: PlayDescribedMusicIntent(),
            phrases: [
                 "Play music that sounds like \(\.$description) in \(AppShortcutPhraseToken.applicationName)",
                 "Play some \(\.$description) music in \(AppShortcutPhraseToken.applicationName)",
                 "Get me some \(\.$description) tunes using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Text to Tunes",
            systemImageName: "sparkles"
         )

         // A remembered lyric line: the words go to the backend's lyric
         // search, which names the one song they belong to. Like Text to
         // Tunes, the placeholder takes any spoken words, and the phrases
         // cannot be conditioned on a configured backend — the intent
         // itself refuses without one, see ``PlayLyricMatchIntent``.
         AppShortcut(
             intent: PlayLyricMatchIntent(),
             phrases: [
                  "Play the song that goes \(\.$lyrics) in \(AppShortcutPhraseToken.applicationName)",
                  "Play the song that goes \(\.$lyrics) using \(AppShortcutPhraseToken.applicationName)",
                  "Play the song with the lyrics \(\.$lyrics) in \(AppShortcutPhraseToken.applicationName)",
                  "Play the song with the lyrics \(\.$lyrics) using \(AppShortcutPhraseToken.applicationName)",
              ],
             shortTitle: "Play Lyric Match",
             systemImageName: "text.quote"
          )

         // Named-item plays; the spoken placeholder binds through the
         // `\(\.$x)` parameter form, matching values offered by
         // `suggestedEntities()`.
        AppShortcut(
            intent: PlaySongIntent(),
            phrases: [
                 "Play \(\.$song) in \(AppShortcutPhraseToken.applicationName)",
                 "Play song \(\.$song) in \(AppShortcutPhraseToken.applicationName)",
                 "Play the song \(\.$song) in \(AppShortcutPhraseToken.applicationName)",
                 "Play \(\.$song) using \(AppShortcutPhraseToken.applicationName)",
                 "Play song \(\.$song) using \(AppShortcutPhraseToken.applicationName)",
                 "Play the song \(\.$song) using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Play Song",
            systemImageName: "music.note"
         )

        AppShortcut(
            intent: PlayAlbumIntent(),
            phrases: [
                 "Play album \(\.$album) in \(AppShortcutPhraseToken.applicationName)",
                 "Play the album \(\.$album) in \(AppShortcutPhraseToken.applicationName)",
                 "Play album \(\.$album) using \(AppShortcutPhraseToken.applicationName)",
                 "Play the album \(\.$album) using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Play Album",
            systemImageName: "music.note.square.stack"
         )

        AppShortcut(
            intent: PlayArtistIntent(),
            phrases: [
                 "Play music by \(\.$artist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play songs by \(\.$artist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play music by \(\.$artist) using \(AppShortcutPhraseToken.applicationName)",
                 "Play songs by \(\.$artist) using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Play Artist",
            systemImageName: "music.mic"
         )

        AppShortcut(
            intent: PlayLatestAlbumIntent(),
            phrases: [
                 "Play the latest album by \(\.$artist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play the newest album by \(\.$artist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play the latest album by \(\.$artist) using \(AppShortcutPhraseToken.applicationName)",
                 "Play the newest album by \(\.$artist) using \(AppShortcutPhraseToken.applicationName)",
            ],
            shortTitle: "Play Latest Album",
            systemImageName: "music.note.square.stack.fill"
        )

        // The request slot is free text (the same echo vessel Text to
        // Tunes uses), so "third album by Architects" binds whole — a
        // phrase can only carry one parameter, which is why the artist
        // rides inside the same slot. AlbumOrdinal splits the ordinal
        // from the artist and clamps the pick to the catalogue end.
        AppShortcut(
            intent: PlayNthAlbumIntent(),
            phrases: [
                 "Play the \(\.$request) in \(AppShortcutPhraseToken.applicationName)",
                 "Play the \(\.$request) using \(AppShortcutPhraseToken.applicationName)",
            ],
            shortTitle: "Play Nth Album",
            systemImageName: "music.note.square.stack"
        )

        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                 "Play my playlist \(\.$playlist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play my \(\.$playlist) playlist in \(AppShortcutPhraseToken.applicationName)",
                 "Play playlist \(\.$playlist) in \(AppShortcutPhraseToken.applicationName)",
                 "Play my playlist \(\.$playlist) using \(AppShortcutPhraseToken.applicationName)",
                 "Play my \(\.$playlist) playlist using \(AppShortcutPhraseToken.applicationName)",
                 "Play playlist \(\.$playlist) using \(AppShortcutPhraseToken.applicationName)",
             ],
            shortTitle: "Play Playlist",
            systemImageName: "music.note.list"
         )
     }

     /// Phrases that must never trigger a Jelly Jams shortcut. "stop"/"pause"
     /// are playback-stop commands, not "play" intents, so the play phrases
     /// above shouldn't sweep them in.
     ///
     /// Constructed on demand as a computed `static var`, exactly like
     /// `appShortcuts`, rather than a stored `static let`/`var`: a stored
     /// global of the non-`Sendable` `NegativeAppShortcutPhrases` would be
     /// rejected as a non-isolated shared-mutable-state global under Swift 6.
     static var negativePhrases: NegativeAppShortcutPhrases {
          NegativeAppShortcutPhrases(phrases: [
               "Stop playing",
               "Stop Jelly Jams",
               "Stop",
               "Pause",
           ])
      }
}
#endif
