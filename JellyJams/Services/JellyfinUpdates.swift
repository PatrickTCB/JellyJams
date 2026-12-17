import Foundation
import JellyfinAPI
import Observation
import OSLog

private let updatesLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "net.aseriesoftubes.JellyJams",
    category: "JellyfinUpdates"
)

/// The SDK supplies the live connection. Tests can deliver the same typed
/// events through a stream without starting a socket or a reconnect loop.
protocol JellyfinEventSource: Sendable {
    var events: AsyncThrowingStream<JellyfinSocket.Session.Event, Error> { get }
    func disconnect()
}

extension JellyfinSocket.Session: JellyfinEventSource {}

/// One event listener per signed-in session, shared by every window. The SDK
/// reconnects the socket; account and library requests run separately so they
/// never hold up an account removal or a server shutdown.
@MainActor
@Observable
final class JellyfinUpdates {
    struct Refresh: Identifiable, Equatable {
        let id: String
        let name: String
        let percent: Double
    }

    private(set) var musicRefreshes: [Refresh] = []

    private let session: SessionStore
    private let cache: LibraryCache
    private let favourites: FavouriteStore
    private let playlists: PlaylistStore
    private let downloads: DownloadStore
    private let handover: HandoverService
    private let retryInterval: Duration
    private let connect: (JellyfinService) -> any JellyfinEventSource

    @ObservationIgnored private var client: JellyfinService?
    @ObservationIgnored private var socket: (any JellyfinEventSource)?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var accountRequest: Task<Void, Never>?
    @ObservationIgnored private var revalidation: Task<Void, Never>?
    @ObservationIgnored private var libraryUpdate: Task<Void, Never>?
    @ObservationIgnored private var changedIDs: Set<String> = []
    @ObservationIgnored private var structuralChange = false
    @ObservationIgnored private var musicFolders: [String: String]?
    @ObservationIgnored private var folderRequest: Task<Void, Never>?
    @ObservationIgnored private var progress: [String: Double] = [:]
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(
        session: SessionStore,
        cache: LibraryCache,
        favourites: FavouriteStore,
        playlists: PlaylistStore,
        downloads: DownloadStore,
        handover: HandoverService,
        retryInterval: Duration = .seconds(15 * 60),
        connect: @escaping (JellyfinService) -> any JellyfinEventSource = { $0.openEventSocket() }
    ) {
        self.session = session
        self.cache = cache
        self.favourites = favourites
        self.playlists = playlists
        self.downloads = downloads
        self.handover = handover
        self.retryInterval = retryInterval
        self.connect = connect
    }

    isolated deinit {
        disconnect()
    }

    func configure(client: JellyfinService?) {
        guard self.client !== client else { return }
        disconnect()
        guard let client, client.credentials != nil else { return }
        self.client = client
        listen(to: client)
    }

    private func listen(to client: JellyfinService, afterCooldown: Bool = false) {
        let started = ContinuousClock.now
        let socket = connect(client)
        self.socket = socket
        listener = Task { [weak self] in
            var attempts = 0
            var connectedAt: ContinuousClock.Instant?
            var shortConnections = 0
            do {
                events: for try await event in socket.events {
                    guard !Task.isCancelled, let self, session.client === client else { return }
                    switch event {
                    case .connecting:
                        // A failed handshake can emit another .connecting
                        // without an intervening .disconnected.
                        attempts += 1
                    case .connected:
                        let gap = connectedAt != nil || attempts > 1 || !session.serverReachable
                            || started.duration(to: .now) >= JellyfinService.healthySocketUptime
                        connectedAt = .now
                        if gap { refreshAccount(from: client) }
                        if gap || afterCooldown { revalidateLibrary(from: client) }
                    case .disconnected:
                        updatesLogger.debug("WebSocket disconnected")
                        socketLost()
                        // The SDK resets its retry budget on the first frame,
                        // even if the proxy immediately closes the connection.
                        if let connectedAt, connectedAt.duration(to: .now) < JellyfinService.healthySocketUptime {
                            shortConnections += 1
                            if shortConnections > JellyfinService.socketRetries { break events }
                        } else {
                            shortConnections = 0
                        }
                    case let .message(message):
                        await receive(message, from: client)
                    }
                }
            } catch JellyfinSocket.Session.SocketError.unauthorized(let status) {
                updatesLogger.info("WebSocket upgrade refused (HTTP \(status, privacy: .public))")
            } catch {
                // Transport errors can contain the authenticated socket URL.
                if !Task.isCancelled { updatesLogger.debug("WebSocket connection attempts failed") }
            }
            guard !Task.isCancelled, let self, session.client === client else { return }
            socket.disconnect()
            self.socket = nil
            listener = nil
            socketLost()
            scheduleRetry()
        }
    }

    /// Transport loss only invalidates transient scan progress. The HTTP
    /// session, including any announced server interruption, is independent.
    private func socketLost() {
        revalidation?.cancel()
        resetRefreshes()
    }

    private func scheduleRetry() {
        updatesLogger.debug("WebSocket retries paused")
        retry = Task { [weak self, retryInterval] in
            do { try await Task.sleep(for: retryInterval) } catch { return }
            guard !Task.isCancelled else { return }
            self?.retryIfNeeded()
        }
    }

    /// A foreground or network transition can shorten the cooldown, but
    /// never replaces an active socket or starts a second authentication read.
    func retryIfNeeded() {
        guard retry != nil, let client, session.client === client else { return }
        retry?.cancel()
        retry = nil
        refreshAccount(from: client, reconnect: true)
    }

    private func disconnect() {
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        socket?.disconnect()
        socket = nil
        client = nil
        cancelPendingWork()
    }

    private func cancelPendingWork() {
        accountRequest?.cancel()
        revalidation?.cancel()
        libraryUpdate?.cancel()
        libraryUpdate = nil
        structuralChange = false
        changedIDs = []
        resetRefreshes()
    }

    /// Messages are not replayed after a gap. Give an unstable connection a
    /// moment to settle before asking visible lists to check their contents.
    private func revalidateLibrary(from client: JellyfinService) {
        revalidation?.cancel()
        revalidation = Task { [session, cache, playlists, favourites] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, session.client === client else { return }
            if !session.serverReachable { await session.checkServerReachability() }
            guard !Task.isCancelled, session.client === client, session.serverReachable else { return }
            cache.requestRevalidation()
            playlists.refreshIfNeeded()
            await favourites.revalidate()
        }
    }

    private func receive(_ message: OutboundWebSocketMessage, from client: JellyfinService) async {
        switch message {
        case let .userDataChangedMessage(message):
            guard let data = message.data, data.userID?.jellyfinID == client.userId?.jellyfinID else { return }
            let changes = UserDataChanges(data.userDataList)
            favourites.apply(changes)
            cache.apply(changes)
            downloads.apply(changes)
        case let .libraryChangedMessage(message):
            guard let data = message.data, data.isEmpty != true else { return }
            let structural = [data.itemsAdded, data.itemsRemoved, data.foldersAddedTo,
                              data.foldersRemovedFrom, data.collectionFolders].contains { $0?.isEmpty == false }
            let ids = data.itemsUpdated ?? []
            guard structural || !ids.isEmpty || data.isEmpty == false else { return }
            scheduleLibraryChange(all: structural || ids.isEmpty, ids: ids)
        case let .userUpdatedMessage(message):
            guard let user = message.data, user.id?.jellyfinID == client.userId?.jellyfinID else { return }
            accountRequest?.cancel()
            session.updateCurrentUser(user, from: client)
            if user.policy == nil || user.name?.isEmpty != false { refreshAccount(from: client) }
        case let .userDeletedMessage(message):
            guard let id = message.data else { return }
            session.userDeleted(id, from: client)
            if !session.isSignedIn { disconnect() }
        case .serverRestartingMessage:
            cancelPendingWork()
            session.serverWillStop(.restarting)
        case .serverShuttingDownMessage:
            cancelPendingWork()
            session.serverWillStop(.shuttingDown)
        case let .refreshProgressMessage(message):
            if let data = message.data { receiveProgress(data, from: client) }
        case let .playstateMessage(message):
            // Basic transport only, applied exactly as a handover command
            // would be. Stop, seek, and the general commands stay ignored.
            let action: HandoverControl.Action?
            switch message.data?.command {
            case .playPause: action = .togglePlayPause
            case .pause: action = .pause
            case .unpause: action = .play
            case .nextTrack: action = .next
            case .previousTrack: action = .previous
            default: action = nil
            }
            if let action { await handover.apply(HandoverControl(action: action)) }
        default:
            break
        }
    }

    private func refreshAccount(from client: JellyfinService, reconnect: Bool = false) {
        accountRequest?.cancel()
        accountRequest = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let user = try? await client.currentUser()
            guard !Task.isCancelled, let self, session.client === client else { return }
            // An upgrade 401/403 may have come from a proxy. Only a matching
            // authenticated HTTP response justifies another batch of attempts.
            guard let user, let id = user.id, id.jellyfinID == client.userId?.jellyfinID else {
                if reconnect { scheduleRetry() }
                return
            }
            session.updateCurrentUser(user, from: client)
            if reconnect { listen(to: client, afterCooldown: true) }
        }
    }

    /// A scan can deliver a burst of changes. Batch them into one revision,
    /// with a fixed window so a sustained scan still updates the screen.
    private func scheduleLibraryChange(all: Bool, ids: [String] = []) {
        structuralChange = structuralChange || all
        if !structuralChange { changedIDs.formUnion(ids.map(\.jellyfinID)) }
        guard libraryUpdate == nil else { return }
        libraryUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, session.client === client else { return }
            libraryUpdate = nil
            let refreshPlaylists = cache.invalidate(changedIDs: structuralChange ? nil : changedIDs)
            structuralChange = false
            changedIDs = []
            if refreshPlaylists { playlists.refresh() }
        }
    }

    // MARK: - Library scans

    private func receiveProgress(_ data: [String: String], from client: JellyfinService) {
        guard let id = data["ItemId"]?.jellyfinID, !id.isEmpty,
              let raw = data["Progress"], let percent = Double(raw), (0...100).contains(percent) else { return }
        if percent == 100 {
            progress[id] = nil
            publishProgress()
            return
        }
        if let musicFolders, musicFolders[id] == nil { return }
        progress[id] = percent
        // A refresh can be cancelled without sending its last 100% update.
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled else { return }
            self?.resetRefreshes()
        }
        if musicFolders != nil {
            publishProgress()
        } else if folderRequest == nil {
            folderRequest = Task { [weak self] in
                let folders = try? await client.musicLibraries()
                guard !Task.isCancelled, let self, session.client === client else { return }
                folderRequest = nil
                guard let folders else { return }
                musicFolders = Dictionary(folders.compactMap { item in
                    item.id.map { ($0.jellyfinID, item.displayName) }
                }, uniquingKeysWith: { first, _ in first })
                publishProgress()
            }
        }
    }

    private func publishProgress() {
        musicRefreshes = progress.compactMap { id, percent in
            guard let name = musicFolders?[id] else { return nil }
            return Refresh(id: id, name: name, percent: percent)
        }.sorted { $0.id < $1.id }
    }

    private func resetRefreshes() {
        expiry?.cancel()
        folderRequest?.cancel()
        folderRequest = nil
        musicFolders = nil
        progress = [:]
        musicRefreshes = []
    }
}
