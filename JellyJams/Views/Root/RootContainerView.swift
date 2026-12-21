import SwiftUI
#if os(iOS)
import CoreSpotlight
#endif

/// Top-level view that swaps between onboarding and the signed-in app based on
/// session state. Service wiring happens in ``AppServices``; this view only
/// renders, and hosts the alerts that need to outlive the screens raising
/// them.
struct RootContainerView: View {
    @Environment(SessionStore.self) private var session
    @Environment(PlayerController.self) private var player
    @Environment(PlayerPresentation.self) private var playerPresentation
    @Environment(HandoverService.self) private var handover
    @Environment(FavouriteStore.self) private var favourites
    #if !os(tvOS)
    @Environment(DownloadStore.self) private var downloads
    #endif
    @Environment(PlaylistStore.self) private var playlistStore
    @Environment(BanStore.self) private var bans
    @Environment(LinkRouter.self) private var linkRouter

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
        #if os(macOS)
        // Once signed in, the library sets its minimum width inside the
        // inspector so SwiftUI can add the column's width to the window.
        .frame(minWidth: session.isSignedIn ? nil : MainShellView.minimumWidth, minHeight: 300)
        #endif
        #if !os(macOS)
        // `jellyjams://` links arrive here on iOS and tvOS. On macOS they
        // come through ``MacAppDelegate`` instead: left to itself, a
        // WindowGroup opens a new window for every URL event, and the
        // delegate routes them into the existing window. The router checks
        // the session itself, so a link landing on the login screen reports
        // that rather than being dropped.
        .onOpenURL { url in
            linkRouter.handle(url)
        }
        #endif
        #if os(iOS)
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            linkRouter.handleSpotlight(activity)
        }
        #endif
        .alert("Browsing Only", isPresented: Bindable(session).isShowingBrowseOnlyNotice) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(JellyfinError.playbackDisabled.userFacingMessage)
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
        // A link that can't be opened — signed out, the wrong server, an
        // item this user can't see — is raised by the router and hosted
        // here, like the rest, so it outlives whatever screen is showing.
        .alert(
            "Couldn’t Open Link",
            isPresented: Binding(
                get: { linkRouter.errorMessage != nil },
                set: { if !$0 { linkRouter.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { linkRouter.dismissError() }
        } message: {
            Text(linkRouter.errorMessage ?? "")
        }
        // A handover failure — a takeover the source refused or never
        // answered — is raised from the player's Move button, hosted here
        // for the same reason as the rest: the alert outlives the affordance.
        .alert(
            "Handover Problem",
            isPresented: Binding(
                get: { handover.monitor?.errorMessage != nil },
                set: { if !$0 { handover.monitor?.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { handover.monitor?.dismissError() }
        } message: {
            Text(handover.monitor?.errorMessage ?? "")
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
        // the current anchor — the source collection, else the track's album —
        // and carries this device's handover identity so the receiver can move
        // the live session, not just open the anchor.
        .userActivity(PlaybackHandoff.activityType, isActive: player.currentItem != nil) { activity in
            let payload = handoverPayload
            handoverLogger.notice("[Handoff] Publishing activity: fps=\(payload?.serverFingerprint ?? "nil", privacy: .public) fpu=\(payload?.userFingerprint ?? "nil", privacy: .public) instance=\(payload?.instance ?? "nil", privacy: .public)")
            PlaybackHandoff.configure(activity, target: player.handoffTarget, handover: payload)
        }
        // A continuation from another device is a request to move the live
        // session here: the handover service finds the source on the LAN and
        // adopts its listen over `POST /takeover`, waiting for the session
        // restore when the tap launched the app. There is no navigation
        // either way — if the takeover fails, the app simply opened on
        // HomeView, and that's that. macOS takes the continuation in
        // ``MacAppDelegate`` instead: SwiftUI never delivers it there.
        #if os(iOS)
        .onContinueUserActivity(PlaybackHandoff.activityType) { activity in
            handoverLogger.notice("[Handoff] Continuation received: userInfo=\(String(describing: activity.userInfo), privacy: .public)")
            guard let payload = PlaybackHandoff.handoverPayload(from: activity) else {
                handoverLogger.error("[Handoff] Activity carries no handover payload; ignoring")
                return
            }
            handover.receiveHandoff(payload)
        }
        #endif
        #endif
        #if os(tvOS)
        // Classic Siri's playback hand-offs from the in-app intent handler
        // land here, whichever screen is showing — including the login
        // screen, where a signed-out request reports itself.
        .siriPlaybackRequests()
        #endif
    }

    #if !os(tvOS)
    /// This device's handover identity for the published activity: the same
    /// server and user fingerprints the handover service advertises, plus
    /// this install's id so a receiver can pick this device out of its browse.
    private var handoverPayload: PlaybackHandoff.HandoverPayload? {
        guard let user = session.currentUser else { return nil }
        return PlaybackHandoff.HandoverPayload(
            serverFingerprint: HandoverIdentity.serverFingerprint(serverId: user.serverId),
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            instance: session.deviceInfo.deviceId
        )
    }
    #endif
}
