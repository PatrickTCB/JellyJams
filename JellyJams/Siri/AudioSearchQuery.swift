#if os(iOS)
import AppIntents
import Foundation
import MediaIntents

extension AudioEntity {
    /// The structured search Siri uses to fill ``PlayAudioIntent``'s
    /// `audioEntity` parameter.
    ///
    /// The audio schema asks the app's ``IntentValueQuery`` for candidates by
    /// handing it an ``AudioSearch``; this query answers for the whole union,
    /// so one ranked candidate list serves every entity kind.
    ///
    /// An open-ended request (`.unspecified`) resolves to the
    /// ``DefaultPlaybackPlaylist`` sentinel, which ``SiriPlayback`` swaps for
    /// the user's configured default at play time (favourites shuffle when
    /// unset). A search that matches nothing resolves to the same sentinel:
    /// a miss plays the default rather than leaving the request unresolved.
    struct AudioSearchQuery {}
}

extension AudioEntity.AudioSearchQuery: IntentValueQuery {
    func values(for input: AudioSearch) async throws -> [AudioEntity] {
        let client = await AppServices.shared.session.client
        guard let client else { return [] }

        switch input.criteria {
        case .searchQuery(let query):
            let found = try await SiriAudioSearch.search(matching: query, client: client)
            if found.isEmpty {
                // A miss still resolves — to the user's default playback —
                // so the request completes instead of leaving Siri
                // cascading into another intent's parameter prompt.
                let setting = await AppServices.shared.preferences.defaultPlayback
                return [AudioEntity(candidate: DefaultPlaybackPlaylist.candidate(setting: setting))]
            }
            return found.map(AudioEntity.init(candidate:))
        case .unspecified:
            // The sentinel stands in for whatever the user configured as
            // their default playback; `SiriPlayback` swaps it at play time.
            let setting = await AppServices.shared.preferences.defaultPlayback
            return [AudioEntity(candidate: DefaultPlaybackPlaylist.candidate(setting: setting))]
        case .url:
            return []
        @unknown default:
            return []
        }
    }
}
#endif
