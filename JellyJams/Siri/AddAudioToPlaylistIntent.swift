#if os(iOS)
import AppIntents
import Foundation

/// "Add this song to my workout playlist."
///
/// Siri fills `audioEntity` from the Now Playing context — the entities
/// ``NowPlayingEntities`` publishes with the playing track — or from a named
/// item, and `playlist` through ``PlaylistQuery``. The write itself goes
/// through ``SiriLibraryActions`` and ``PlaylistStore``, so permissions and
/// feedback match the in-app sheet exactly.
///
/// Like ``PlayAudioIntent``, this intent deliberately has no App Shortcut
/// phrases: `audioEntity` is a `@UnionValue`, which phrases cannot
/// interpolate, so a phrase would leave it unfilled and make Siri ask what
/// to add. The audio schema's routing fills it instead.
@AppIntent(schema: .audio.addToPlaylist)
struct AddAudioToPlaylistIntent {
    static let title: LocalizedStringResource = "Add to Playlist"
    static let description = IntentDescription(
        LocalizedStringResource(
            "Adds a song, album or artist from your Jellyfin library to one of your playlists.",
            comment: "Description of the Add to Playlist intent shown in the Shortcuts gallery."
        ),
        categoryName: LocalizedStringResource(
            "Audio",
            comment: "Shortcuts gallery category name for Jelly Jams audio intents."
        ),
        searchKeywords: [
            LocalizedStringResource("add to playlist", comment: "Shortcuts search keyword for the Add to Playlist intent."),
            LocalizedStringResource("add song", comment: "Shortcuts search keyword for the Add to Playlist intent."),
        ]
    )

    // MARK: Parameters

    // Filled by the system from the Now Playing context or the named item;
    // schema intents expect these slots to be populated before perform().
    var audioEntity: AudioEntity
    var playlist: PlaylistEntity

    // MARK: Perform

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        guard let client = services.session.client else {
            throw AppIntentError(wrapping: SiriIntentError.notSignedIn)
        }
        let confirmation = try await SiriLibraryActions.add(
            audioEntity,
            to: playlist,
            client: client,
            playlists: services.playlistStore
        )
        return .result(dialog: IntentDialog(stringLiteral: confirmation))
    }
}
#endif