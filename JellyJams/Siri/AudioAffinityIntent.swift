#if os(iOS)
import AppIntents
import Foundation

/// The affinity states the audio schema speaks, mapped onto the app's two
/// feelings: a favourite on the Jellyfin server, and a ban on the Jelly Jams
/// Backend that keeps the item out of the playlists it generates.
@AppEnum(schema: .audio.affinityState)
enum AffinityState: String {
    case like
    case dislike
    case unset

    static let caseDisplayRepresentations: [AffinityState: DisplayRepresentation] = [
        .like: DisplayRepresentation(title: "Like"),
        .dislike: DisplayRepresentation(title: "Dislike"),
        .unset: DisplayRepresentation(title: "Unset"),
    ]
}

/// "Love this song." / "I don't like this song." / "Ban this song."
///
/// Siri fills `target` from the Now Playing context — the entities
/// ``NowPlayingEntities`` publishes with the playing track — and reads the
/// feeling from the request. A like is a favourite; a dislike is a ban, the
/// app's negative feeling; unset clears both. The writes go through
/// ``SiriLibraryActions`` and the same stores the UI uses, so the lock
/// screen heart and every in-app affordance follow along.
///
/// Like ``PlayAudioIntent``, this intent deliberately has no App Shortcut
/// phrases: `target` is a `@UnionValue`, which phrases cannot interpolate.
/// The audio schema's routing fills it instead.
@AppIntent(schema: .audio.updateAudioAffinity)
struct UpdateAudioAffinityIntent {
    static let title: LocalizedStringResource = "Love or Ban"
    static let description = IntentDescription(
        LocalizedStringResource(
            "Loves or bans the song, album or artist that's playing. A love adds it to your favourites; a ban keeps it out of the playlists Jelly Jams generates.",
            comment: "Description of the Love or Ban intent shown in the Shortcuts gallery."
        ),
        categoryName: LocalizedStringResource(
            "Audio",
            comment: "Shortcuts gallery category name for Jelly Jams audio intents."
        ),
        searchKeywords: [
            LocalizedStringResource("love song", comment: "Shortcuts search keyword for the Love or Ban intent."),
            LocalizedStringResource("like song", comment: "Shortcuts search keyword for the Love or Ban intent."),
            LocalizedStringResource("ban song", comment: "Shortcuts search keyword for the Love or Ban intent."),
            LocalizedStringResource("dislike song", comment: "Shortcuts search keyword for the Love or Ban intent."),
        ]
    )

    // MARK: Parameters

    // Filled by the system from the request and the Now Playing context;
    // schema intents expect these slots to be populated before perform().
    var affinityState: AffinityState
    var target: AudioEntity

    // MARK: Perform

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        guard let client = services.session.client else {
            throw AppIntentError(wrapping: SiriIntentError.notSignedIn)
        }
        let confirmation = try await SiriLibraryActions.updateAffinity(
            affinityState,
            of: target,
            client: client,
            favourites: services.favourites,
            bans: services.bans
        )
        return .result(dialog: IntentDialog(stringLiteral: confirmation))
    }
}
#endif