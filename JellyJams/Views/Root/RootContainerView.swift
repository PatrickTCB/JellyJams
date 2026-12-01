import SwiftUI

/// Top-level view that swaps between onboarding and the signed-in app based on
/// session state. Service wiring happens in ``AppServices``; this view only
/// renders, and hosts the alerts that need to outlive the screens raising
/// them.
struct RootContainerView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PlayerController.self) private var player
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(LibraryRouter.self) private var router
    @Environment(FavouriteStore.self) private var favourites
    #if !os(tvOS)
    @Environment(DownloadStore.self) private var downloads
    #endif
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(BanStore.self) private var bans
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if session.isRestoring {
                ProgressView()
            } else if session.isSignedIn {
                MainShellView()
            } else {
                ServerLoginView()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS) || os(tvOS)
            if phase == .background || phase == .inactive {
                player.savePlaybackState()
            }
            #endif
        }
        .alert(
            "Account Error",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { session.dismissError() }
        } message: {
            Text(session.errorMessage ?? "")
        }
        .alert(
            "Playback Problem",
            isPresented: Binding(
                get: { player.errorMessage != nil },
                set: { if !$0 { player.dismissError() } }
            )
        ) {
            Button("Retry") { player.retry() }
            if player.canGoNext {
                Button("Skip") { player.next() }
            }
            Button("OK", role: .cancel) { player.dismissError() }
        } message: {
            Text(player.errorMessage ?? "")
        }
        // Favourite writes are raised from rows and menus that are often on
        // their way out by the time the write fails, so the alert is hosted
        // here on a view that stays put rather than on the affordance itself.
        .alert(
            "Couldn’t Update Favourite",
            isPresented: Binding(
                get: { favourites.errorMessage != nil },
                set: { if !$0 { favourites.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { favourites.dismissError() }
        } message: {
            Text(favourites.errorMessage ?? "")
        }
        #if !os(tvOS)
        // No download errors on tvOS: downloads are hidden there, the system
        // being free to purge anything saved without warning.
        .alert(
            "Download Problem",
            isPresented: Binding(
                get: { downloads.errorMessage != nil },
                set: { if !$0 { downloads.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { downloads.dismissError() }
        } message: {
            Text(downloads.errorMessage ?? "")
        }
        #endif
        // Playlist writes are raised from context menus that are on their way
        // out by the time the request fails, so the alert is hosted here on a
        // view that stays put rather than on the affordance itself.
        .alert(
            "Playlist Problem",
            isPresented: Binding(
                get: { playlistStore.actionErrorMessage != nil },
                set: { if !$0 { playlistStore.dismissActionError() } }
            )
        ) {
            Button("OK", role: .cancel) { playlistStore.dismissActionError() }
        } message: {
            Text(playlistStore.actionErrorMessage ?? "")
        }
        // A playlist write's outcome is felt rather than seen, and hosted here
        // for the same reason as the alert: the sending menu has already
        // dismissed.
        .sensoryFeedback(trigger: playlistStore.playlistOutcome) { _, outcome in
            outcome.map { $0.succeeded ? SensoryFeedback.success : .error }
        }
        // Ban sends are raised from context menus that dismiss the moment
        // their button is chosen, so their failures come home here too.
        .alert(
            "Couldn’t Ban",
            isPresented: Binding(
                get: { bans.actionErrorMessage != nil },
                set: { if !$0 { bans.dismissActionError() } }
            )
        ) {
            Button("OK", role: .cancel) { bans.dismissActionError() }
        } message: {
            Text(bans.actionErrorMessage ?? "")
        }
        // A ban's outcome is felt rather than seen, and hosted here for the
        // same reason as the alert: the sending menu has already dismissed.
        .sensoryFeedback(trigger: bans.banOutcome) { _, outcome in
            outcome.map { $0.succeeded ? SensoryFeedback.success : .error }
        }
        // Playback's start and stop are felt wherever they come from — a track
        // tap, Siri, CarPlay, the lock screen, the queue running out — so the
        // trigger is the player's own state rather than a press: reading the
        // state at press time raced the periodic time observer, which rewrites
        // `isPlaying` from `timeControlStatus`, while triggering on the
        // transition fires only on a real change. A heavy impact makes it
        // unmistakable. While the player is up it answers from ``PlayerView``
        // itself (the active presentation), so this stands down then to keep
        // the two from double-firing.
        .sensoryFeedback(trigger: player.isPlaying) { _, _ in
            playerPresentation.isShowingPlayer ? nil : SensoryFeedback.impact(weight: .heavy, intensity: 1)
        }
        // The Siri Remote's play/pause button, for every screen the shell
        // pushes. Sheets are their own presentations and wear the modifier
        // themselves — see ``remotePlayPause()``.
        .remotePlayPause()
        #if !os(tvOS)
        // Publish the listen for Handoff while a track is loaded. The system
        // re-runs the update right before continuation, so the payload names
        // the current anchor — the source collection, else the track's album.
        .userActivity(PlaybackHandoff.activityType, isActive: player.currentItem != nil) { activity in
            PlaybackHandoff.configure(activity, target: player.handoffTarget)
        }
        // A continuation from another device opens the item it names. Only
        // meaningful once signed in: the identifier resolves against this
        // device's server, and a signed-out launch lands on the login screen.
        .onContinueUserActivity(PlaybackHandoff.activityType) { activity in
            guard session.isSignedIn, let target = PlaybackHandoff.target(from: activity) else { return }
            router.open(target)
        }
        #endif
        #if os(tvOS)
        // Classic Siri's playback hand-offs from the JellyJamsSiri extension
        // land here, whichever screen is showing — including the login
        // screen, where a signed-out request reports itself.
        .siriPlaybackRequests()
        #endif
    }
}
