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

/// Owns the handover feature: this device's advertisement and API server,
/// the browse for other devices' sessions, and the monitor the player UI
/// follows when one is picked up.
///
/// Lifecycle rules, all reconciled from observations rather than timers:
/// - Advertise while signed in with a local session (playing *or paused*).
/// - Browse while foregrounded and signed in, once the user has first opened
///   the handover menu — even during local playback.
/// - With no local session, auto-monitor the most recently active discovered
///   device; local playback always takes precedence and ends monitoring.
/// - Returning to this device from the menu holds that rule off — the device
///   stays its own, idle or not — until a local listen starts.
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
            // Returning to the foreground re-asserts the advertisement too:
            // iOS can fail or silently unregister a suspended app's listener,
            // and with the player paused nothing else re-reconciles it — the
            // device would stay invisible to every peer until a force quit.
            if isForeground { reconcileAdvertising() }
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
    @ObservationIgnored private var fingerprint: String?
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
    /// Holds off auto-monitoring while a takeover is landing: between the
    /// monitor ending and the adopted queue arriving there is a moment with
    /// neither, and the reconciler must not fill it with a new monitor.
    @ObservationIgnored private var isTakingOver = false
    /// The user steered back to this device from a monitored session: stay
    /// local — even idle, even with sessions discovered — until a local
    /// listen starts or a remote session is picked again. Without this the
    /// reconciler's idle rule would snap the same session straight back up.
    /// Exposed for the views and tests; only the reconciler reads it.
    private(set) var staysLocal = false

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
            pendingHandoff = nil
            return
        }
        // Awaiting wiring, not awaiting a failure: a signed-out device keeps
        // the payload until the next sign-in transition re-runs this.
        guard client != nil else { return }
        pendingHandoff = nil
        Task { await continueHandoff(pending.payload) }
    }
    #endif

    init(router: PlaybackRouter) {
        self.router = router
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
            for await _ in Observations({ preferences.handoverDeviceName }).dropFirst() {
                self?.reconcileAdvertising()
            }
        }
        playerObservation?.cancel()
        playerObservation = Task { [weak self, weak player] in
            guard let player else { return }
            let state = Observations({
                (player.currentItem?.id, player.isPlaying, player.queue.map(\.id), player.isShuffled, player.repeatMode)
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
        self.fingerprint = user.map { HandoverIdentity.fingerprint(userId: $0.id, serverURL: $0.serverURL) }
        self.authenticator = client.map { client in
            HandoverAuthenticator { token in try await client.userId(forToken: token) }
        }
        // A hold on monitoring is this user's choice about a session they
        // were watching; it does not survive the sign-in transition.
        staysLocal = false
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
        // Picking a session is an answer to the hold either way.
        staysLocal = false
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
    /// The hold on auto-monitoring (``staysLocal``) is what keeps it there.
    func returnToLocal() {
        guard monitor != nil else { return }
        endMonitoring()
        staysLocal = true
    }

    /// "Move playback session here": the source answers its exact position
    /// and pauses; this device adopts the listen and becomes the player.
    func movePlaybackHere() {
        guard let monitor, let player else { return }
        Task {
            guard let snapshot = await monitor.takeOver() else { return }
            isTakingOver = true
            endMonitoring()
            await player.takeOver(snapshot)
            isTakingOver = false
            reconcileMonitoring()
        }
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
    /// no further fallback, so the app simply stays where it opened.
    func continueHandoff(_ payload: PlaybackHandoff.HandoverPayload) async -> Bool {
        guard let fingerprint, payload.fingerprint == fingerprint,
              let client, let token = client.credentials?.token, let player,
              HandoverKeys.configured != nil
        else { return false }
        // The continuation arrives as the app foregrounds; make sure the
        // browse is running so the source can be found. Ask first, and set
        // the foreground flag second: a foreground reconcile with browsing
        // not yet asked stands its radios down — and clears the devices the
        // source is waiting among. The explicit reconcile covers the warm
        // path, where the flag was already set so its observer never runs.
        isBrowsingRequested = true
        isForeground = true
        reconcileBrowsing()
        guard let device = await waitForDevice(instanceId: payload.instance, timeout: 8) else { return false }
        do {
            let response = try await HandoverHTTPClient.post(
                endpoint: device.endpoint,
                path: "/takeover",
                token: token,
                timeout: 8
            )
            guard response.status == 200 else { return false }
            let snapshot = try JSONDecoder().decode(HandoverSnapshot.self, from: response.body)
            isTakingOver = true
            endMonitoring()
            await player.takeOver(snapshot)
            isTakingOver = false
            reconcileMonitoring()
            return true
        } catch {
            return false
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

    private func monitorLost(_ deviceId: String) {
        discoveredDevices.removeAll { $0.id == deviceId }
        if monitor?.device.id == deviceId {
            endMonitoring()
        }
        reconcileMonitoring()
    }

    private func reconcileMonitoring() {
        guard let player, !isTakingOver else { return }
        // Local playback takes precedence: starting a local listen ends
        // monitoring, exactly as the ditch-on-select rule promises — and
        // answers a hold from the menu: a listen here is the clearest
        // possible statement that this device is where the user wants to be.
        if player.currentItem != nil {
            staysLocal = false
            if monitor != nil { endMonitoring() }
            return
        }
        // A monitored device that has gone away ends the monitor.
        if let monitor, !discoveredDevices.contains(where: { $0.id == monitor.device.id }) {
            endMonitoring()
        }
        // Idle with sessions about: follow the most recently active one —
        // unless the user steered back to this device and nothing here has
        // played since.
        if monitor == nil, !staysLocal, let first = discoveredDevices.first {
            beginMonitoring(first)
        }
    }

    /// Makes a browse's full list of discovered devices current and
    /// reconciles monitoring against it. The browse answers it with what
    /// survives fingerprint and version filtering; the tests drive it
    /// directly, since a unit-test host runs no Bonjour.
    func publish(discovered devices: [HandoverDevice]) {
        discoveredDevices = devices
        reconcileMonitoring()
    }

    // MARK: - Advertising

    private func reconcileAdvertising() {
        // Without the release key there is nothing this build could seal,
        // so it advertises nothing: a source build simply has no handover.
        let shouldAdvertise = client != nil && HandoverKeys.configured != nil && player?.currentItem != nil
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
            "fp": fingerprint ?? "",
            "cls": HandoverIdentity.deviceClass,
            "name": effectiveDeviceName,
            "instance": instanceId ?? "",
            "v": String(HandoverIdentity.protocolVersion),
            "active": String(Int(Date().timeIntervalSince1970)),
        ])
    }

    // MARK: - Browsing

    private func reconcileBrowsing() {
        // The same stand-down as advertising, at the other radio: no key,
        // no browsing, so unkeyed builds never even list each other.
        let shouldBrowse = isBrowsingRequested && isForeground && client != nil && HandoverKeys.configured != nil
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
        guard let fingerprint, let instanceId else {
            discoveredDevices = []
            return
        }
        var found: [HandoverDevice] = []
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let txt) = result.metadata,
                  txt["fp"] == fingerprint,
                  txt["instance"] != instanceId,
                  txt["v"] == String(HandoverIdentity.protocolVersion)
            else { continue }
            let id = txt["instance"] ?? name
            let existing = discoveredDevices.first { $0.id == id }
            found.append(HandoverDevice(
                id: id,
                name: txt["name"] ?? name,
                deviceClass: txt["cls"] ?? "desktopcomputer",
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
            return .unauthorized(reason: reason)
        case .success(let opened):
            token = opened
        }
        do {
            guard let verified = try await authenticator.userId(forToken: token), verified == userId else {
                return .unauthorized
            }
        } catch {
            // The verifying server could not be reached: fail closed.
            return .serviceUnavailable
        }
        switch (request.method, request.path) {
        case ("GET", "/session"):
            guard var snapshot = player?.handoverSnapshot() else { return .notFound }
            snapshot.seq = seq
            snapshot.deviceName = effectiveDeviceName
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            return .json(data)
        case ("POST", "/takeover"):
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
    /// would. Appends resolve their item ids against this device's server;
    /// queue edits map the named entry ids back to offsets.
    func apply(_ command: HandoverControl) async {
        guard let player else { return }
        switch command.action {
        case .togglePlayPause: player.togglePlayPause()
        case .play: player.playOrResume()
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
        case .removeFromQueue:
            guard let entryIds = command.entryIds else { return }
            let wanted = Set(entryIds)
            let offsets = IndexSet(player.queue.indices.filter { wanted.contains(player.queue[$0].id) })
            player.removeFromQueue(atOffsets: offsets)
        case .playAt:
            guard let entryId = command.entryId,
                  let index = player.queue.firstIndex(where: { $0.id == entryId }) else { return }
            player.play(atQueueIndex: index)
        }
    }
}
