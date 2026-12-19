import Foundation
import Network
import Observation
import OSLog

/// One active playback session discovered on the LAN: enough to show it in
/// the handover menu (name, kind, preview) and to reach its API (endpoint).
/// The id is the advertising device's install id, so the same device keeps
/// its identity — and its preview — across browse updates.
struct HandoverDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let deviceClass: String
    /// The account the device is signed into (`fpu` in its TXT), as an MD5
    /// of the user id. A controller compares it against its own: the
    /// same-user handover ("Move playback session here") is offered only
    /// when they match. Nil from a device built before the split.
    var userFingerprint: String? = nil
    /// The listen the device is advertising (`sid` in its TXT): the id a
    /// controller remembers to resume following after a relaunch. Nil from
    /// a device built before listens advertised their identity.
    var sessionId: String? = nil
    let endpoint: NWEndpoint
    var lastActive: Date
    var previewTitle: String?
    var previewArtist: String?

    var symbolName: String { HandoverIdentity.symbol(for: deviceClass) }

    /// The menu's second line: "Song by Artist", truncated by the view.
    var previewSubtitle: String? {
        guard let previewTitle else { return nil }
        if let previewArtist, !previewArtist.isEmpty {
            return "\(previewTitle) by \(previewArtist)"
        }
        return previewTitle
    }
}

/// The session this device was last following, persisted so the next launch
/// can resume it: which account it belonged to (the same server and user
/// fingerprints the browse filters on), which device advertised it, and
/// which listen. The listen id is the source's `listenId` as its TXT
/// published it — stable across the source's track advances, so a resume
/// lands on the same listen even an hour and twenty tracks later.
struct RememberedMonitor: Codable, Equatable, Sendable {
    let serverFingerprint: String
    let userFingerprint: String
    let instanceId: String
    let listenId: String
}

/// Owns the handover feature: this device's advertisement and API server,
/// the browse for other devices' sessions, and the monitor the player UI
/// follows when one is picked up.
///
/// Lifecycle rules, all reconciled from observations rather than timers:
/// - Advertise while signed in with a local session (playing *or paused*).
/// - Browse while foregrounded and signed in, once the user has first opened
///   the handover menu — even during local playback.
/// - Monitoring only begins from an explicit pick in the handover menu — or
///   from resuming a remembered pick (below). An idle device stays its own,
///   however many sessions the browse discovers.
///   The app's own play and queue actions command the monitored device
///   through the router, so they never start a local listen; one that starts
///   anyway (Siri) takes precedence and ends monitoring.
/// - A picked session is remembered (device, listen, account) so a relaunch
///   or a return to the foreground can resume following it while the same
///   listen is still going — but only when controlling a session was the
///   last thing this app was doing. The memory survives backgrounding and
///   force quits; it is forgotten when the user returns to local, the listen
///   is taken over or lost, a local listen takes precedence, or the account
///   signs out — every path that brings playback back to this device.
/// - CarPlay attaching steers back to this device: the car's templates drive
///   the phone's own player, so monitoring ends on connect.
/// - Selecting a device while playing locally ditches the local listen the
///   way playing another album would.
@MainActor
@Observable
final class HandoverService {
    private(set) var discoveredDevices: [HandoverDevice] = []
    private(set) var monitor: RemotePlaybackMonitor?
    let router: PlaybackRouter

    /// Set from the app's scene phase. Browsing — and the local-network
    /// permission it asks for — belongs to the foreground only.
    var isForeground = false {
        didSet {
            reconcileBrowsing()
            if isForeground {
                // Returning to the foreground re-asserts the advertisement too:
                // iOS can fail or silently unregister a suspended app's listener,
                // and with the player paused nothing else re-reconciles it — the
                // device would stay invisible to every peer until a force quit.
                reconcileAdvertising()
                // And re-arms the resume of a remembered session: the last
                // thing this app was doing may have been controlling one.
                armResume()
            } else {
                // Standing down suspends the attempt, not the memory: the
                // next foreground (or launch) tries again from what was kept.
                dropResume(clearMemory: false)
            }
        }
    }

    /// Set the first time the user opens the handover menu. Nothing touches
    /// the local network before then, so the permission prompt only ever
    /// lands in answer to a tap — never during launch, where on slow devices
    /// it stalled the launch screen. Once set, browsing follows the
    /// foreground for the rest of the process.
    private(set) var isBrowsingRequested = false

    /// The user opened the handover menu: start browsing (raising the
    /// local-network prompt on first use).
    func requestBrowsing() {
        guard !isBrowsingRequested else { return }
        isBrowsingRequested = true
        reconcileBrowsing()
    }

    /// Pull to refresh: drop the running browse and start a fresh one, then
    /// give it a moment to answer so the refresh control has something to
    /// wait on. The device list is kept until the new browse reports, so a
    /// monitored session is not ended by the restart.
    func refreshDevices() async {
        isBrowsingRequested = true
        browser?.cancel()
        browser = nil
        previewTask?.cancel()
        previewTask = nil
        reconcileBrowsing()
        try? await Task.sleep(for: .seconds(2))
    }

    @ObservationIgnored private weak var player: PlayerController?
    @ObservationIgnored private weak var downloads: DownloadStore?
    @ObservationIgnored private weak var preferences: PreferencesStore?
    @ObservationIgnored private var client: JellyfinService?
    @ObservationIgnored private var userId: String?
    @ObservationIgnored private var serverFingerprint: String?
    @ObservationIgnored private var userFingerprint: String?
    @ObservationIgnored private var instanceId: String?
    @ObservationIgnored private var authenticator: HandoverAuthenticator?
    @ObservationIgnored private(set) var server: HandoverHTTPServer?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var playerObservation: Task<Void, Never>?
    @ObservationIgnored private var nameObservation: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    /// Bumped on every local state change so monitors can tell something
    /// happened between their five-second polls.
    @ObservationIgnored private var seq = 0
    /// Holds off reconciliation while a takeover is landing: the monitor
    /// stays up until the adopted queue arrives, and the reconciler must not
    /// act on the moment with both — ending the monitor is the takeover's
    /// call, once it knows whether the listen landed.
    @ObservationIgnored private var isTakingOver = false

    #if !os(tvOS)
    /// A Handoff continuation waiting for this device's sign-in wiring: the
    /// source's identity, and the moment it stops being worth adopting.
    private struct PendingHandoff {
        let payload: PlaybackHandoff.HandoverPayload
        let expires: Date
    }

    /// How long a continuation waits for the session restore to land before
    /// it goes stale. Long enough for a cold launch's keychain read, short
    /// enough that a handoff tapped at a login screen is not resurrected
    /// minutes later, when the user signed in for its own sake.
    private static let handoffWindow: TimeInterval = 15

    /// The continuation waiting for this device to be able to act on it.
    private var pendingHandoff: PendingHandoff?

    /// A Handoff continuation awaiting sign-in, cleared once attempted.
    /// Exposed for the tests.
    var isAwaitingHandoff: Bool { pendingHandoff != nil }

    /// The handoff icon was tapped on the source device: grab this device
    /// and adopt the live session. A continuation can arrive before the
    /// session restore has wired up the client — a cold launch from the
    /// macOS Dock or the iOS app switcher is exactly this — so the payload
    /// waits for ``configure(client:user:deviceInfo:)`` rather than being
    /// dropped. On success the listen lands here and plays; on any failure
    /// nothing further happens: the app simply opened on HomeView, and
    /// that's that. `window` is how long the wait may run, shortened only
    /// by the staleness test.
    func receiveHandoff(_ payload: PlaybackHandoff.HandoverPayload, window: TimeInterval? = nil) {
        pendingHandoff = PendingHandoff(
            payload: payload,
            expires: Date().addingTimeInterval(window ?? Self.handoffWindow)
        )
        attemptPendingHandoff()
    }

    /// Adopts a handoff that waited for the sign-in wiring, if one is
    /// pending and still fresh. An expired payload is dropped here rather
    /// than attempted: sign-in minutes after the tap is its own story.
    private func attemptPendingHandoff() {
        guard let pending = pendingHandoff else { return }
        guard Date() < pending.expires else {
            handoverLogger.error("[Handoff] Pending handoff expired before sign-in wiring landed")
            pendingHandoff = nil
            return
        }
        // Awaiting wiring, not awaiting a failure: a signed-out device keeps
        // the payload until the next sign-in transition re-runs this.
        guard client != nil else {
            handoverLogger.notice("[Handoff] No client yet; holding handoff until sign-in wiring")
            return
        }
        pendingHandoff = nil
        Task {
            let ok = await continueHandoff(pending.payload)
            handoverLogger.notice("[Handoff] continueHandoff finished: success=\(ok, privacy: .public)")
        }
    }
    #endif

    // MARK: - Remembered session

    /// The session this device was last following, as the sign-in wiring
    /// loaded it: nil when nothing was remembered, or the memory belonged to
    /// another account. Exposed for the tests.
    private(set) var rememberedMonitor: RememberedMonitor?

    /// A resume waiting for the browse to surface the remembered device:
    /// the record it must match, and the moment it stops trying. Armed by
    /// the foreground, suspended (memory kept) by the background.
    private struct PendingResume {
        let record: RememberedMonitor
        let expires: Date
    }

    private var pendingResume: PendingResume?
    @ObservationIgnored private var resumeTimeout: Task<Void, Never>?
    private let defaults: UserDefaults
    /// How long a resume attempt waits for the browse to find the remembered
    /// device before giving up and forgetting it. Tests shrink it.
    private let resumeWindow: TimeInterval
    private static let monitorKey = "jellyjams.handoverMonitor"

    init(router: PlaybackRouter, defaults: UserDefaults = .standard, resumeWindow: TimeInterval = 30) {
        self.router = router
        self.defaults = defaults
        self.resumeWindow = resumeWindow
    }

    /// Records the session being followed, so the next launch can resume it.
    /// A device that advertises no listen id (an older build) leaves nothing
    /// to match against — and supersedes whatever was remembered before.
    private func rememberMonitor(for device: HandoverDevice) {
        guard let serverFingerprint, let userFingerprint,
              let sessionId = device.sessionId, !sessionId.isEmpty else {
            forgetRememberedMonitor()
            return
        }
        let record = RememberedMonitor(
            serverFingerprint: serverFingerprint,
            userFingerprint: userFingerprint,
            instanceId: device.id,
            listenId: sessionId
        )
        rememberedMonitor = record
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Self.monitorKey)
        }
    }

    private func forgetRememberedMonitor() {
        rememberedMonitor = nil
        defaults.removeObject(forKey: Self.monitorKey)
    }

    /// Loads the memory at sign-in wiring and asks for the browse when it
    /// names this account's session on another device. A memory that cannot
    /// apply — another account, this same install, an unkeyed build — is
    /// dropped rather than kept: it would never match anything. The attempt
    /// itself is armed by the foreground, so a background launch (a Siri
    /// intent) keeps the memory until the user actually opens the app.
    private func loadRememberedMonitor() {
        guard let serverFingerprint, let userFingerprint, let instanceId,
              let data = defaults.data(forKey: Self.monitorKey),
              let record = try? JSONDecoder().decode(RememberedMonitor.self, from: data),
              record.serverFingerprint == serverFingerprint,
              record.userFingerprint == userFingerprint,
              record.instanceId != instanceId,
              !record.listenId.isEmpty,
              HandoverKeys.configured != nil
        else {
            forgetRememberedMonitor()
            return
        }
        rememberedMonitor = record
        // Browsing here raises no local-network prompt at launch: a memory
        // only exists because the user picked a session in a previous run,
        // which already asked. A denied permission simply finds nothing, and
        // the window closes on it.
        isBrowsingRequested = true
        reconcileBrowsing()
        // The foreground transition normally arms this (a launch starts
        // backgrounded); arm here only if wiring lands already foregrounded.
        if isForeground { armResume() }
    }

    /// Arms the resume attempt: a remembered session, no monitor and no
    /// local listen, and nothing already in flight. The memory's existence
    /// is itself the "was controlling a session" test — every path that
    /// brings playback back to this device (return to local, takeover, a
    /// local listen taking precedence, sign-out) forgets it, so a device
    /// that was last playing its own listen never arms a resume. Internal
    /// so the tests can drive the foreground arming without running Bonjour.
    func armResume() {
        guard let record = rememberedMonitor,
              monitor == nil, pendingResume == nil, !isTakingOver,
              player?.currentItem == nil
        else { return }
        pendingResume = PendingResume(
            record: record,
            expires: Date().addingTimeInterval(resumeWindow)
        )
        resumeTimeout?.cancel()
        let window = resumeWindow
        resumeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(window))
            // A cancelled sleeper was superseded or dropped already; it must
            // not act on the pending attempt that replaced it.
            guard !Task.isCancelled, let self, self.pendingResume != nil else { return }
            self.dropResume(clearMemory: true)
        }
    }

    private func dropResume(clearMemory: Bool) {
        pendingResume = nil
        resumeTimeout?.cancel()
        resumeTimeout = nil
        if clearMemory { forgetRememberedMonitor() }
    }

    /// The resume's question, asked of every browse update: is the remembered
    /// device there, still advertising the remembered listen? Found → follow
    /// it again, exactly as a menu pick would. There with a different listen →
    /// the session is over; give up at once. Absent → keep waiting until the
    /// window closes.
    private func attemptResume(from devices: [HandoverDevice]) {
        guard let pending = pendingResume, let player, !isTakingOver else { return }
        guard Date() < pending.expires else {
            dropResume(clearMemory: true)
            return
        }
        // A local listen takes precedence over a resume, the same rule the
        // monitor follows; reconcileMonitoring drops the attempt when one
        // starts.
        guard monitor == nil, player.currentItem == nil else { return }
        guard let device = devices.first(where: { $0.id == pending.record.instanceId }) else { return }
        guard device.sessionId == pending.record.listenId else {
            dropResume(clearMemory: true)
            return
        }
        dropResume(clearMemory: false)
        beginMonitoring(device)
    }

    /// Keeps the memory current while following: a source that starts a new
    /// listen changes its advertised session, and the resume must name the
    /// listen actually being followed, not the one the pick landed on.
    private func refreshRememberedSession(from devices: [HandoverDevice]) {
        guard let monitor,
              let device = devices.first(where: { $0.id == monitor.device.id }),
              let sessionId = device.sessionId, !sessionId.isEmpty,
              let record = rememberedMonitor,
              record.instanceId == device.id, record.listenId != sessionId
        else { return }
        rememberMonitor(for: device)
    }

    /// The process-lifetime wiring: the player whose state is advertised
    /// and whose precedence ends monitoring.
    func configure(player: PlayerController, downloads: DownloadStore, preferences: PreferencesStore) {
        self.player = player
        self.downloads = downloads
        self.preferences = preferences
        nameObservation?.cancel()
        nameObservation = Task { [weak self, weak preferences] in
            guard let preferences else { return }
            // Both advertise-affecting preferences: the name peers list, and
            // the open flag that decides who may control this device.
            for await _ in Observations({ (preferences.handoverDeviceName, preferences.allowsNetworkControl) }).dropFirst() {
                self?.reconcileAdvertising()
            }
        }
        playerObservation?.cancel()
        playerObservation = Task { [weak self, weak player] in
            guard let player else { return }
            let state = Observations({
                (player.currentItem?.id, player.isPlaying, player.queue.map(\.id), player.isShuffled, player.repeatMode, player.listenId)
            })
            for await _ in state.dropFirst() {
                guard let self else { return }
                self.seq += 1
                self.reconcileAdvertising()
                self.reconcileMonitoring()
            }
        }
    }

    /// The signed-in wiring, re-run on every sign-in transition: identity,
    /// the token verifier, and the two radios' lifecycles.
    func configure(client: JellyfinService?, user: SessionStore.StoredUser?, deviceInfo: DeviceInfo) {
        self.client = client
        self.userId = user?.id
        self.instanceId = deviceInfo.deviceId
        self.serverFingerprint = user.map { HandoverIdentity.serverFingerprint(serverId: $0.serverId) }
        self.userFingerprint = user.map { HandoverIdentity.userFingerprint(userId: $0.id) }
        self.authenticator = client.map { client in
            HandoverAuthenticator { token in try await client.userId(forToken: token) }
        }
        if client != nil {
            loadRememberedMonitor()
        } else {
            endMonitoring()
            // A sign-out forgets the followed session with everything else
            // the account recorded.
            dropResume(clearMemory: true)
        }
        reconcileAdvertising()
        reconcileBrowsing()
        #if !os(tvOS)
        // A Handoff continuation may have landed before this wiring did —
        // a cold launch hands the activity over while the session restore
        // is still running. Adopt it now the client and identity are here.
        attemptPendingHandoff()
        #endif
    }

    // MARK: - Monitoring

    /// The user picked a device in the handover menu. A local listen is
    /// ditched first — the same replacement semantics as playing another
    /// album — then the picked session is followed.
    func select(_ device: HandoverDevice) {
        guard monitor?.device.id != device.id else { return }
        // An explicit pick supersedes any launch resume still in flight.
        dropResume(clearMemory: false)
        if player?.currentItem != nil {
            player?.abandonForMonitoring()
        }
        endMonitoring()
        beginMonitoring(device)
    }

    /// The menu's entry for this device: stop following the remote session
    /// and stay on this device's own listen. The local queue was ditched to
    /// start following in the first place, so this lands on an empty player
    /// — the same "Not Playing" screen a queue listened to its end gives.
    /// Nothing snaps back: monitoring only ever begins from a menu pick.
    func returnToLocal() {
        guard monitor != nil else { return }
        endMonitoring()
        forgetRememberedMonitor()
    }

    /// Whether the monitored session may be moved here: the handover
    /// (takeover) stays limited to the same user even while the source has
    /// opened control to the network, so another account's device offers
    /// no move at all — the player hides the button on this.
    var canMovePlaybackHere: Bool {
        guard let monitor, let userFingerprint else { return false }
        return monitor.device.userFingerprint == userFingerprint
    }

    /// "Move playback session here": the source answers its exact position
    /// and pauses; this device adopts the listen and becomes the player. A
    /// listen that can't land here leaves this device following the source,
    /// which is put back to playing if it was.
    func movePlaybackHere() {
        guard let monitor, let player, canMovePlaybackHere else { return }
        Task {
            guard let snapshot = await monitor.takeOver() else { return }
            let landed = await adopt(snapshot, into: player)
            if !landed {
                handoverLogger.error("[Handoff] Move here did not land: none of the source's queue resolved here")
                monitor.takeoverDidNotLand(resumingSource: snapshot.isPlaying)
            }
        }
    }

    /// Lands a listen its source has already paused and handed over. Any
    /// monitor stays up until the adopted queue is in place, so a listen
    /// that can't land here — none of its tracks resolve against this
    /// device's server — leaves this device where it was. Answers whether
    /// the listen landed.
    private func adopt(_ snapshot: HandoverSnapshot, into player: PlayerController) async -> Bool {
        isTakingOver = true
        let landed = await player.takeOver(snapshot)
        isTakingOver = false
        if landed {
            endMonitoring()
            // This device is the player now; there is no session to resume.
            forgetRememberedMonitor()
        }
        reconcileMonitoring()
        return landed
    }

    func endMonitoring() {
        monitor?.stop()
        monitor = nil
        router.monitor = nil
    }

    #if !os(tvOS)
    /// A Handoff continuation naming a source device: find it on the LAN and
    /// adopt its live listen with `POST /takeover`. Returns false when the
    /// source is a different account, this build cannot seal a credential,
    /// the source cannot be found in time, or the takeover fails — there is
    /// no further fallback, so the app simply stays where it opened. A
    /// source that paused to hand over a listen that then couldn't land
    /// here is put back to playing.
    func continueHandoff(_ payload: PlaybackHandoff.HandoverPayload) async -> Bool {
        handoverLogger.notice("[Handoff] continueHandoff: payload fps=\(payload.serverFingerprint, privacy: .public) fpu=\(payload.userFingerprint, privacy: .public) instance=\(payload.instance, privacy: .public); local fps=\(self.serverFingerprint ?? "nil", privacy: .public) fpu=\(self.userFingerprint ?? "nil", privacy: .public) instance=\(self.instanceId ?? "nil", privacy: .public)")
        // The handover is same-user only, open flag or not: both the server
        // and the account must match before any discovery or network call.
        guard let serverFingerprint, let userFingerprint,
              payload.serverFingerprint == serverFingerprint,
              payload.userFingerprint == userFingerprint,
              let client, let token = client.credentials?.token, let player,
              HandoverKeys.configured != nil
        else {
            handoverLogger.error("[Handoff] Precondition failed: serverMatch=\(payload.serverFingerprint == self.serverFingerprint, privacy: .public) userMatch=\(payload.userFingerprint == self.userFingerprint, privacy: .public) client=\(self.client != nil, privacy: .public) token=\(self.client?.credentials?.token != nil, privacy: .public) player=\(self.player != nil, privacy: .public) keys=\(HandoverKeys.configured != nil, privacy: .public)")
            return false
        }
        // The continuation arrives as the app foregrounds; make sure the
        // browse is running so the source can be found. Ask first, and set
        // the foreground flag second: a foreground reconcile with browsing
        // not yet asked stands its radios down — and clears the devices the
        // source is waiting among. Setting `isForeground` triggers
        // `reconcileBrowsing()` via `didSet` (the explicit call below is
        // defensive).
        isBrowsingRequested = true
        isForeground = true
        reconcileBrowsing()
        guard let device = await waitForDevice(instanceId: payload.instance, timeout: 8) else {
            handoverLogger.error("[Handoff] Source \(payload.instance, privacy: .public) not found within 8s. browser=\(self.browser != nil, privacy: .public) isForeground=\(self.isForeground, privacy: .public) discovered=\(self.discoveredDevices.map(\.id), privacy: .public)")
            return false
        }
        handoverLogger.notice("[Handoff] Found source \(device.name, privacy: .public) at \(String(describing: device.endpoint), privacy: .public); POST /takeover")
        do {
            let response = try await HandoverHTTPClient.post(
                endpoint: device.endpoint,
                path: "/takeover",
                token: token,
                timeout: 8
            )
            handoverLogger.notice("[Handoff] /takeover answered status=\(response.status, privacy: .public) bytes=\(response.body.count, privacy: .public)")
            guard response.status == 200 else {
                handoverLogger.error("[Handoff] /takeover body: \(String(decoding: response.body, as: UTF8.self), privacy: .public)")
                return false
            }
            let snapshot = try JSONDecoder().decode(HandoverSnapshot.self, from: response.body)
            handoverLogger.notice("[Handoff] Adopting snapshot: title=\(snapshot.currentTitle ?? "nil", privacy: .public) t=\(snapshot.currentTime, privacy: .public) playing=\(snapshot.isPlaying, privacy: .public)")
            guard await adopt(snapshot, into: player) else {
                handoverLogger.error("[Handoff] Takeover did not land: none of the source's queue resolved here")
                if snapshot.isPlaying { await resumeSource(at: device.endpoint, token: token) }
                return false
            }
            handoverLogger.notice("[Handoff] Takeover landed: currentItem=\(player.currentItem != nil, privacy: .public) isPlaying=\(player.isPlaying, privacy: .public)")
            return true
        } catch {
            handoverLogger.error("[Handoff] /takeover failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Puts back a source that paused to hand its listen over, when the
    /// listen then couldn't land here. Best-effort: the source's own
    /// controls remain the fallback.
    private func resumeSource(at endpoint: NWEndpoint, token: String) async {
        do {
            let body = try JSONEncoder().encode(HandoverControl(action: .play))
            let response = try await HandoverHTTPClient.post(endpoint: endpoint, path: "/control", token: token, body: body)
            if response.status != 204 {
                handoverLogger.error("[Handoff] Source refused to resume: status=\(response.status, privacy: .public)")
            }
        } catch {
            handoverLogger.error("[Handoff] Could not resume the source: \(String(describing: error), privacy: .public)")
        }
    }

    /// Waits for the browse to surface the named source. The browse may have
    /// only just started (a cold continuation), so this polls rather than
    /// expecting the device to be present at once.
    private func waitForDevice(instanceId: String, timeout: TimeInterval) async -> HandoverDevice? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let device = discoveredDevices.first(where: { $0.id == instanceId }) { return device }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return discoveredDevices.first(where: { $0.id == instanceId })
    }
    #endif

    private func beginMonitoring(_ device: HandoverDevice) {
        guard let client, let token = client.credentials?.token else { return }
        rememberMonitor(for: device)
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: client,
            token: token,
            downloads: downloads
        ) { [weak self] in
            self?.monitorLost(device.id)
        }
        self.monitor = monitor
        router.monitor = monitor
        monitor.start()
    }

    /// The monitored device stopped answering: let it go, and forget the
    /// session with it — a resume must not chase a device that is gone.
    /// Internal so the tests can drive the loss without waiting out three
    /// five-second polls.
    func monitorLost(_ deviceId: String) {
        discoveredDevices.removeAll { $0.id == deviceId }
        if monitor?.device.id == deviceId {
            endMonitoring()
            forgetRememberedMonitor()
        }
        reconcileMonitoring()
    }

    private func reconcileMonitoring() {
        guard let player, !isTakingOver else { return }
        // A local listen takes precedence: the app's play actions route to
        // the monitored device, so one starting here came from a device-local
        // surface (Siri) — the clearest possible statement that this device
        // is where the user wants to be. It ends monitoring, exactly as the
        // ditch-on-select rule promises.
        if player.currentItem != nil {
            if monitor != nil { endMonitoring() }
            // The listen is here now — a resume would be chasing a session
            // this device has already superseded.
            dropResume(clearMemory: true)
            return
        }
        // A monitored device that has gone away ends the monitor. Nothing
        // takes its place: an idle device stays its own until the user picks
        // a session in the handover menu.
        if let monitor, !discoveredDevices.contains(where: { $0.id == monitor.device.id }) {
            endMonitoring()
        }
    }

    /// Makes a browse's full list of discovered devices current and
    /// reconciles monitoring against it. The browse answers it with what
    /// survives fingerprint and version filtering; the tests drive it
    /// directly, since a unit-test host runs no Bonjour.
    func publish(discovered devices: [HandoverDevice]) {
        discoveredDevices = devices
        refreshRememberedSession(from: devices)
        attemptResume(from: devices)
        reconcileMonitoring()
    }

    // MARK: - Advertising

    private func reconcileAdvertising() {
        // Without the release key there is nothing this build could seal,
        // so it advertises nothing: a source build simply has no handover.
        let shouldAdvertise = client != nil && HandoverKeys.configured != nil && player?.currentItem != nil
        handoverLogger.notice("[Handoff] reconcileAdvertising: shouldAdvertise=\(shouldAdvertise, privacy: .public) instance=\(self.instanceId ?? "nil", privacy: .public)")
        guard shouldAdvertise else {
            server?.stop()
            server = nil
            return
        }
        if let server, server.isAlive {
            server.updateService(name: effectiveDeviceName, txtRecord: currentTXT())
        } else {
            // A dead wrapper — the listener failed while the app was away —
            // is replaced, not refreshed: updating a nil listener's service
            // is a no-op that would leave this device invisible forever.
            let server = HandoverHTTPServer { [weak self] request in
                guard let self else { return .serviceUnavailable }
                return await self.handle(request)
            }
            server.onFailure = { [weak self, weak server] in
                guard let self, let server else { return }
                Task { @MainActor in
                    guard self.server === server else { return }
                    self.server = nil
                    // While foregrounded, recover at once; while away, the
                    // foreground reconcile starts the fresh listener.
                    if self.isForeground { self.reconcileAdvertising() }
                }
            }
            self.server = server
            Task {
                do {
                    _ = try await server.start(
                        serviceName: effectiveDeviceName,
                        txtRecord: currentTXT()
                    )
                } catch {
                    handoverLogger.error("Could not start the handover server: \(error.localizedDescription, privacy: .public)")
                    if self.server === server { self.server = nil }
                }
            }
        }
    }

    /// The name to advertise: the listener's chosen handover name when set,
    /// else the system device name (generic on iOS without an entitlement).
    /// The handover menu's own row is named by this too, so this device
    /// lists exactly what its peers list it as.
    var effectiveDeviceName: String {
        let custom = preferences?.handoverDeviceName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? HandoverIdentity.deviceName : custom
    }

    private func currentTXT() -> NWTXTRecord {
        NWTXTRecord([
            "fps": serverFingerprint ?? "",
            "fpu": userFingerprint ?? "",
            // Whether any user on the same server may control this device:
            // peers browse it to decide visibility, and the API relaxes its
            // session and control routes to match. The handover (takeover)
            // stays same-user regardless.
            "open": String(preferences?.allowsNetworkControl ?? false),
            "cls": HandoverIdentity.deviceClass,
            "name": effectiveDeviceName,
            "instance": instanceId ?? "",
            "v": String(HandoverIdentity.protocolVersion),
            "active": String(Int(Date().timeIntervalSince1970)),
            // The listen's identity, so a controller can remember it and
            // resume following after a relaunch. An opaque id, not a
            // credential: it grants nothing — every request still presents
            // the sealed token. The preview stays authenticated-only.
            "sid": player?.listenId.uuidString ?? "",
        ])
    }

    // MARK: - Browsing

    private func reconcileBrowsing() {
        // The same stand-down as advertising, at the other radio: no key,
        // no browsing, so unkeyed builds never even list each other.
        let shouldBrowse = isBrowsingRequested && isForeground && client != nil && HandoverKeys.configured != nil
        handoverLogger.notice("[Handoff] reconcileBrowsing: shouldBrowse=\(shouldBrowse, privacy: .public) requested=\(self.isBrowsingRequested, privacy: .public) foreground=\(self.isForeground, privacy: .public) client=\(self.client != nil, privacy: .public) keys=\(HandoverKeys.configured != nil, privacy: .public)")
        if shouldBrowse {
            guard browser == nil else { return }
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: HandoverIdentity.serviceType, domain: "local"),
                using: .tcp
            )
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor in self?.applyBrowseResults(results) }
            }
            browser.start(queue: .main)
            self.browser = browser
            startPreviewPolling()
        } else {
            browser?.cancel()
            browser = nil
            previewTask?.cancel()
            previewTask = nil
            if !discoveredDevices.isEmpty {
                discoveredDevices = []
                reconcileMonitoring()
            }
        }
    }

    private func applyBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard let serverFingerprint, let userFingerprint, let instanceId else {
            discoveredDevices = []
            return
        }
        var found: [HandoverDevice] = []
        for result in results {
            if case .bonjour(let txt) = result.metadata {
                handoverLogger.notice("[Handoff] Browse result \(String(describing: result.endpoint), privacy: .public): fps=\(txt["fps"] ?? "nil", privacy: .public) fpu=\(txt["fpu"] ?? "nil", privacy: .public) open=\(txt["open"] ?? "nil", privacy: .public) instance=\(txt["instance"] ?? "nil", privacy: .public) v=\(txt["v"] ?? "nil", privacy: .public) (local fps=\(serverFingerprint, privacy: .public) fpu=\(userFingerprint, privacy: .public) v=\(HandoverIdentity.protocolVersion, privacy: .public))")
            } else {
                handoverLogger.notice("[Handoff] Browse result \(String(describing: result.endpoint), privacy: .public) has no TXT metadata")
            }
            // Same server always; the same user, or a source that has opened
            // control to every user on the network.
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let txt) = result.metadata,
                  txt["fps"] == serverFingerprint,
                  txt["fpu"] == userFingerprint || txt["open"] == "true",
                  txt["instance"] != instanceId,
                  txt["v"] == String(HandoverIdentity.protocolVersion)
            else { continue }
            let id = txt["instance"] ?? name
            let existing = discoveredDevices.first { $0.id == id }
            found.append(HandoverDevice(
                id: id,
                name: txt["name"] ?? name,
                deviceClass: txt["cls"] ?? "desktopcomputer",
                userFingerprint: txt["fpu"].flatMap { $0.isEmpty ? nil : $0 },
                sessionId: txt["sid"].flatMap { $0.isEmpty ? nil : $0 },
                endpoint: result.endpoint,
                lastActive: Date(timeIntervalSince1970: Double(txt["active"] ?? "") ?? 0),
                previewTitle: existing?.previewTitle,
                previewArtist: existing?.previewArtist
            ))
        }
        found.sort { $0.lastActive > $1.lastActive }
        publish(discovered: found)
    }

    /// Keeps the menu's preview lines fresh: a quick `GET /session` per
    /// discovered device every five seconds while browsing. The monitored
    /// device is skipped — its own monitor already polls it.
    private func startPreviewPolling() {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                await self.refreshPreviews()
            }
        }
    }

    private func refreshPreviews() async {
        guard let token = client?.credentials?.token else { return }
        for device in discoveredDevices where device.id != monitor?.device.id {
            guard let response = try? await HandoverHTTPClient.get(
                endpoint: device.endpoint,
                path: "/session",
                token: token,
                timeout: 3
            ), response.status == 200,
                  let snapshot = try? JSONDecoder().decode(HandoverSnapshot.self, from: response.body)
            else { continue }
            guard let index = discoveredDevices.firstIndex(where: { $0.id == device.id }) else { continue }
            if discoveredDevices[index].previewTitle != snapshot.currentTitle
                || discoveredDevices[index].previewArtist != snapshot.currentArtist {
                discoveredDevices[index].previewTitle = snapshot.currentTitle
                discoveredDevices[index].previewArtist = snapshot.currentArtist
            }
        }
    }

    // MARK: - API

    private func handle(_ request: HandoverHTTPServer.Request) async -> HandoverHTTPServer.Response {
        guard let userId, let authenticator else { return .serviceUnavailable }
        guard let key = HandoverKeys.configured else { return .serviceUnavailable }
        // With control opened to the network, reading the session and
        // applying control commands ask for no credential at all — any peer
        // on the LAN may steer. The handover (takeover) is never opened: it
        // moves the listen to the asking device, so it stays same-user.
        let openRoute = (preferences?.allowsNetworkControl ?? false)
            && ((request.method == "GET" && request.path == "/session")
                || (request.method == "POST" && request.path == "/control"))
        if !openRoute {
            guard let presented = HandoverHTTPServer.credential(fromAuthorization: request.headers["authorization"]) else {
                return .unauthorized
            }
            // Unseal first, verify second: a credential this build cannot read
            // is a build-skew story, answered with the reason the asking device
            // can name. The token behind it still answers /Users/Me exactly as
            // before — sealing never loosened the identity check.
            let token: String
            switch key.unpack(presented.packed, claiming: presented.keyVersion) {
            case .failure(let reason):
                handoverLogger.error("[Handoff] Rejected \(request.method, privacy: .public) \(request.path, privacy: .public): cannot unseal credential (\(String(describing: reason), privacy: .public))")
                return .unauthorized(reason: reason)
            case .success(let opened):
                token = opened
            }
            do {
                guard let verified = try await authenticator.userId(forToken: token), verified == userId else {
                    handoverLogger.error("[Handoff] Rejected \(request.method, privacy: .public) \(request.path, privacy: .public): token user mismatch")
                    return .unauthorized
                }
            } catch {
                handoverLogger.error("[Handoff] Rejected \(request.method, privacy: .public) \(request.path, privacy: .public): verify failed \(String(describing: error), privacy: .public)")
                // The verifying server could not be reached: fail closed.
                return .serviceUnavailable
            }
        }
        switch (request.method, request.path) {
        case ("GET", "/session"):
            guard var snapshot = player?.handoverSnapshot() else { return .notFound }
            snapshot.seq = seq
            snapshot.deviceName = effectiveDeviceName
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            return .json(data)
        case ("POST", "/takeover"):
            handoverLogger.notice("[Handoff] Serving POST /takeover (has item=\(self.player?.currentItem != nil, privacy: .public))")
            guard let snapshot = player?.handoverTakeoverSnapshot() else { return .notFound }
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            return .json(data)
        case ("POST", "/control"):
            guard let command = try? JSONDecoder().decode(HandoverControl.self, from: request.body) else {
                return .badRequest
            }
            await apply(command)
            return HandoverHTTPServer.Response(status: 204, body: Data())
        default:
            return .notFound
        }
    }

    /// Applies a remote command to the local player exactly as a local tap
    /// would. Appends and new listens resolve their item ids against this
    /// device's server; queue edits map the named entry ids back to offsets.
    func apply(_ command: HandoverControl) async {
        guard let player else { return }
        switch command.action {
        case .togglePlayPause: player.togglePlayPause()
        case .play: player.resume()
        case .pause: player.pause()
        case .next: player.next()
        case .previous: player.previous()
        case .toggleShuffle: player.toggleShuffle()
        case .cycleRepeat: player.cycleRepeatMode()
        case .toggleInfiniteQueue:
            // The switch is the player's preference, so the source flips
            // its own — and the observation the player keeps on it tops
            // the listen up right away, exactly as a local tap would.
            guard let preferences, preferences.isBackendConfigured else { return }
            preferences.infiniteQueueEnabled.toggle()
        case .clearUpcoming: player.clearUpcoming()
        case .addToQueue:
            guard let ids = command.itemIds, let client,
                  let items = try? await client.tracks(byIds: ids), !items.isEmpty else { return }
            player.addToQueue(items)
        case .playNext:
            guard let ids = command.itemIds, let client,
                  let items = try? await client.tracks(byIds: ids), !items.isEmpty else { return }
            player.playNext(items)
        case .playItems:
            guard let ids = command.itemIds, let client,
                  let items = try? await client.tracks(byIds: ids), !items.isEmpty else { return }
            let source = command.source.flatMap { saved in
                ItemType(rawValue: saved.type).map { BaseItemDto(id: saved.id, name: saved.name, type: $0) }
            }
            player.play(items, startAt: command.startIndex ?? 0, shuffled: command.shuffled ?? false, source: source)
        case .removeFromQueue:
            guard let entryIds = command.entryIds else { return }
            let wanted = Set(entryIds)
            let offsets = IndexSet(player.queue.indices.filter { wanted.contains(player.queue[$0].id) })
            player.removeFromQueue(atOffsets: offsets)
        case .moveQueue:
            guard let entryIds = command.entryIds else { return }
            let movedIDs = Set(entryIds)
            let offsets = IndexSet(player.queue.indices.filter { movedIDs.contains(player.queue[$0].id) })
            guard !offsets.isEmpty else { return }
            // The anchor names the entry the block lands in front of, in
            // the queue as it is now; a block moving to the end names none,
            // and an anchor that has since gone — or that names a moved
            // entry — reads the same way. `moveQueue` takes its destination
            // as a gap in the pre-move queue, which is exactly the anchor's
            // own index.
            let destination = command.destinationEntryId.flatMap { anchor in
                movedIDs.contains(anchor) ? nil : player.queue.firstIndex { $0.id == anchor }
            } ?? player.queue.count
            player.moveQueue(fromOffsets: offsets, toOffset: destination)
        case .playAt:
            guard let entryId = command.entryId,
                  let index = player.queue.firstIndex(where: { $0.id == entryId }) else { return }
            player.play(atQueueIndex: index)
        }
    }
}
