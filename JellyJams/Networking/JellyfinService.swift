import Foundation
import Get
import JellyfinAPI
import Synchronization

/// Authenticated session details for a signed-in Jellyfin user.
struct ServerCredentials: Sendable, Hashable {
    var userId: String
    var token: String
    var policy: UserMediaPolicy?
}

/// App-level access to Jellyfin built entirely on the official Swift SDK.
final class JellyfinService: Sendable {
    let baseURL: URL
    let deviceInfo: DeviceInfo
    /// A policy update belongs to the same authenticated session. Keep the
    /// client (including the socket and any outstanding requests) alive.
    private let sessionCredentials: Mutex<ServerCredentials?>
    var credentials: ServerCredentials? { sessionCredentials.withLock { $0 } }
    private let apiClient: JellyfinAPI.JellyfinClient
    /// The injected loading configuration, kept so ``authenticated(with:)``
    /// hands back a client on the same loading system: a test's stubbed
    /// configuration must survive sign-in, not just dress the probe. Nil in
    /// production, where every client builds the default setup.
    private let sessionConfiguration: URLSessionConfiguration?

    private static let defaultFields: [JellyfinAPI.ItemFields] = [
        .genres,
        .dateCreated,
        .childCount,
        .parentID,
        .primaryImageAspectRatio,
        .overview,
        .mediaSources,
    ]

    /// Upper bound when expanding a collection (album/artist/genre) to tracks.
    private static let maxCollectionTracks = 500
    private static let maxPlaylists = 500
    /// Jellyfin passes playlist additions as a query string, so long selections
    /// are sent in batches to stay clear of server URL length limits.
    private static let playlistBatchSize = 100

    init(
        baseURL: URL,
        deviceInfo: DeviceInfo,
        credentials: ServerCredentials? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.deviceInfo = deviceInfo
        self.sessionCredentials = Mutex(credentials)
        self.sessionConfiguration = sessionConfiguration

        let networkConfiguration: URLSessionConfiguration
        if let sessionConfiguration {
            networkConfiguration = sessionConfiguration
        } else {
            let config = URLSessionConfiguration.default
            config.httpAdditionalHeaders = ["User-Agent": "\(deviceInfo.clientName)/\(deviceInfo.version) \(deviceInfo.deviceOS)"]
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            config.waitsForConnectivity = true
            networkConfiguration = config
        }
        Self.registerAuditProtocol(in: networkConfiguration)

        apiClient = JellyfinAPI.JellyfinClient(
            configuration: .init(
                url: baseURL,
                accessToken: credentials?.token,
                client: deviceInfo.clientName,
                deviceName: deviceInfo.deviceName,
                deviceID: deviceInfo.deviceId,
                version: deviceInfo.version
            ),
            sessionConfiguration: networkConfiguration
        )
    }

    /// Appends the debug-only downloads tripwire to a session's protocol list.
    /// Registered last, so an injected stub keeps priority and the audit only
    /// ever observes requests.
    static func registerAuditProtocol(in configuration: URLSessionConfiguration) {
        #if DEBUG
        configuration.protocolClasses = (configuration.protocolClasses ?? []) + [DownloadsAuditProtocol.self]
        #endif
    }

    func authenticated(with credentials: ServerCredentials) -> JellyfinService {
        JellyfinService(baseURL: baseURL, deviceInfo: deviceInfo, credentials: credentials, sessionConfiguration: sessionConfiguration)
    }

    var userId: String? { credentials?.userId }
    var policy: UserMediaPolicy { credentials?.policy ?? UserMediaPolicy() }

    func updatePolicy(_ policy: UserMediaPolicy?) {
        sessionCredentials.withLock { $0?.policy = policy }
    }

    /// Updated by the session's reachability checks. Until Jellyfin confirms
    /// this connection is local, apply the remote limit if there is one.
    @MainActor var isInServerNetwork = false
    @MainActor var streamingBitrateLimit: Int? {
        isInServerNetwork ? nil : policy.remoteBitrateLimit
    }

    private func requireUserId() throws -> String {
        guard let userId = credentials?.userId else { throw JellyfinError.notAuthenticated }
        return userId
    }

    private func validated(_ result: BaseItemDtoQueryResult) throws -> BaseItemDtoQueryResult {
        guard (result.items ?? []).allSatisfy({ $0.id != nil }) else {
            throw JellyfinError.missingItemIdentifier
        }
        return result
    }

    // MARK: - Auth & server

    func publicSystemInfo() async throws -> JellyfinAPI.PublicSystemInfo {
        try await apiClient.send(Paths.getPublicSystemInfo).value
    }

    static let socketRetries = 3
    static let healthySocketUptime: Duration = .seconds(30)

    /// The SDK handles short outages with exponential backoff. Bound that
    /// burst: even a failed upgrade can post device capabilities twice.
    /// Media control is advertised so non-Apple clients can drive the basic
    /// transport (play, pause, next, previous); Bonjour handover remains the
    /// primary, full-featured remote-control path.
    func openEventSocket() -> JellyfinSocket.Session {
        apiClient.socket(supportsMediaControl: true, supportedCommands: [], playableMediaTypes: [.audio])
            .connect(reconnectAttempts: Self.socketRetries, healthyUptime: Self.healthySocketUptime)
    }

    func currentUser() async throws -> JellyfinAPI.UserDto {
        try await apiClient.send(Paths.getCurrentUser).value
    }

    /// RefreshProgress carries a folder id, but no name or media type.
    func musicLibraries() async throws -> [BaseItemDto] {
        let request = Paths.getUserViews(parameters: .init(userID: try requireUserId()))
        let result = try await apiClient.send(request).value
        return (result.items ?? []).filter { $0.collectionType == .music }
    }
    
    /// Only capped users need Jellyfin's view of the connection. The endpoint
    /// check doubles as the ping and works behind a reverse proxy, where the
    /// server address alone can't distinguish a LAN connection from a remote one.
    func connectionStatus() async -> (reachable: Bool, isInNetwork: Bool) {
        if policy.remoteBitrateLimit != nil, !policy.isBrowseOnly {
            do {
                let endpoint = try await apiClient.send(Paths.getEndpointInfo).value
                return (true, endpoint.isInNetwork == true || endpoint.isLocal == true)
            } catch is URLError {
                return (false, false)
            } catch {
                // A server without endpoint information may still be reachable.
                // Fall back to the usual ping, retaining the remote limit.
            }
        }
        do {
            _ = try await apiClient.send(Paths.getPingSystem)
            return (true, false)
        } catch {
            return (false, false)
        }
    }

    func authenticateByName(username: String, password: String) async throws -> JellyfinAPI.AuthenticationResult {
        try await apiClient.signIn(username: username, password: password)
    }

    /// The user a presented access token authenticates as, verified by the
    /// server itself (`GET /Users/Me`) — the handover API's check that a
    /// request comes from a device signed into this same account. A token
    /// the server rejects answers nil; any other failure throws, so the
    /// caller can fail closed rather than wave an unverified request through.
    func userId(forToken token: String) async throws -> String? {
        let probe = JellyfinService(
            baseURL: baseURL,
            deviceInfo: deviceInfo,
            credentials: ServerCredentials(userId: "", token: token)
        )
        do {
            return try await probe.apiClient.send(Paths.getCurrentUser).value.id
        } catch APIError.unacceptableStatusCode(401) {
            return nil
        }
    }

    // MARK: - Quick Connect

    /// Whether the server offers Quick Connect sign-in
    /// (`GET /QuickConnect/Enabled`). The endpoint answers a bare JSON
    /// boolean; a server too old to know it answers 404, and any failure
    /// reads as disabled — the caller's next step is the password form
    /// either way.
    func isQuickConnectEnabled() async -> Bool {
        do {
            let data = try await apiClient.send(Paths.getQuickConnectEnabled).value
            return (try? JSONDecoder().decode(Bool.self, from: data)) == true
        } catch {
            return false
        }
    }

    /// Starts a Quick Connect sign-in (`POST /QuickConnect/Initiate`): the
    /// code to show the user, and the secret that polls for their approval.
    /// A server with Quick Connect turned off refuses the initiation itself
    /// (401), which reads as ``JellyfinError/quickConnectNotEnabled`` the
    /// same as the enabled check saying so.
    func initiateQuickConnect() async throws -> (secret: String, code: String) {
        let result: JellyfinAPI.QuickConnectResult
        do {
            result = try await apiClient.send(Paths.initiateQuickConnect).value
        } catch APIError.unacceptableStatusCode(401) {
            throw JellyfinError.quickConnectNotEnabled
        }
        guard let secret = result.secret, let code = result.code else {
            throw JellyfinError.incompleteQuickConnectResponse
        }
        return (secret, code)
    }

    /// Whether the user has approved the Quick Connect code yet
    /// (`GET /QuickConnect/Connect`). A secret the server no longer knows —
    /// expired, or never issued — answers 404, which reads as
    /// ``JellyfinError/quickConnectExpired``: the code is dead, and only a
    /// fresh initiation can revive the flow.
    func isQuickConnectAuthenticated(secret: String) async throws -> Bool {
        do {
            return try await apiClient.send(Paths.getQuickConnectState(secret: secret)).value.isAuthenticated == true
        } catch APIError.unacceptableStatusCode(404) {
            throw JellyfinError.quickConnectExpired
        }
    }

    /// Exchanges an approved Quick Connect secret for a user session
    /// (`POST /Users/AuthenticateWithQuickConnect`) — the same
    /// `AuthenticationResult` a password sign-in answers with.
    func authenticateWithQuickConnect(secret: String) async throws -> JellyfinAPI.AuthenticationResult {
        try await apiClient.signIn(quickConnectSecret: secret)
    }

    func logout() async throws {
        try await apiClient.send(Paths.reportSessionEnded)
    }

    /// The item with `id`, or `nil` when the server won't show it to this
    /// user — deleted or mistyped (404), or owned by someone else, which some
    /// servers answer with 403 rather than the 404 a hidden item usually
    /// gets. Any other failure throws.
    func item(byId id: String) async throws -> BaseItemDto? {
        let userId = try requireUserId()
        do {
            return try await apiClient.send(Paths.getItem(itemID: id, userID: userId)).value
        } catch APIError.unacceptableStatusCode(404) {
            return nil
        } catch APIError.unacceptableStatusCode(403) {
            return nil
        }
    }

    // MARK: - Library

    func getItems(
        parentId: String? = nil,
        includeItemTypes: [ItemType]? = nil,
        mediaTypes: [MediaType]? = nil,
        recursive: Bool? = nil,
        sortBy: SortBy? = nil,
        sortOrder: SortOrder? = nil,
        searchTerm: String? = nil,
        filters: [ItemFilter]? = nil,
        genres: [String]? = nil,
        genreIds: [String]? = nil,
        artistIds: [String]? = nil,
        albumArtistIds: [String]? = nil,
        contributingArtistIds: [String]? = nil,
        albumIds: [String]? = nil,
        ids: [String]? = nil,
        startIndex: Int? = nil,
        limit: Int? = nil,
        fields: [JellyfinAPI.ItemFields]? = JellyfinService.defaultFields
    ) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        // Playlist grids and the mixed item lookup for Home pins both offer
        // deletion. Jellyfin reports it separately from permission to edit.
        var fields = fields
        if includeItemTypes == [.playlist] || (includeItemTypes == nil && ids != nil) {
            fields?.append(.canDelete)
        }
        let request = Paths.getItems(
            parameters: .init(
                userID: userId,
                startIndex: startIndex,
                limit: limit,
                isRecursive: recursive,
                searchTerm: searchTerm,
                sortOrder: sortOrder.map { [$0] },
                parentID: parentId,
                fields: fields,
                includeItemTypes: includeItemTypes,
                filters: filters,
                mediaTypes: mediaTypes,
                sortBy: sortBy?.sdkValues,
                genres: genres,
                enableUserData: true,
                artistIDs: artistIds,
                albumArtistIDs: albumArtistIds,
                contributingArtistIDs: contributingArtistIds,
                albumIDs: albumIds,
                ids: ids,
                genreIDs: genreIds,
                enableTotalRecordCount: true,
                enableImages: true
            )
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    func getAlbumArtists(
        searchTerm: String? = nil,
        sortBy: SortBy? = .sortName,
        sortOrder: SortOrder? = .ascending,
        filters: [ItemFilter]? = nil,
        startIndex: Int? = nil,
        limit: Int? = nil
    ) async throws -> BaseItemDtoQueryResult {
        try await getItems(
            includeItemTypes: [.musicArtist],
            recursive: true,
            sortBy: sortBy,
            sortOrder: sortOrder,
            searchTerm: searchTerm,
            filters: filters,
            startIndex: startIndex,
            limit: limit
        )
    }

    func getGenres(
        searchTerm: String? = nil,
        startIndex: Int? = nil,
        limit: Int? = nil
    ) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        let request = Paths.getGenres(
            parameters: .init(
                startIndex: startIndex,
                limit: limit,
                searchTerm: searchTerm,
                fields: [.primaryImageAspectRatio, .itemCounts],
                includeItemTypes: [.audio, .musicGenre],
                userID: userId,
                sortBy: [.sortName],
                sortOrder: [.ascending],
                enableImages: true,
                enableTotalRecordCount: true
            )
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    // MARK: - Similar items

    /// Albums the server considers similar to `itemId` (`/Albums/{id}/Similar`).
    func getSimilarAlbums(itemId: String?, limit: Int) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        let request = Paths.getSimilarAlbums(
            itemID: itemId,
            parameters: .init(userID: userId, limit: limit, fields: Self.defaultFields)
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    /// Artists the server considers similar to `itemId` (`/Artists/{id}/Similar`).
    func getSimilarArtists(itemId: String?, limit: Int) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        let request = Paths.getSimilarArtists(
            itemID: itemId,
            parameters: .init(userID: userId, limit: limit, fields: Self.defaultFields)
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    // MARK: - Instant mix

    /// Songs the server mixes from a seed song, album, artist or playlist
    /// (`/Items/{id}/InstantMix`), in the order it suggests playing them.
    func getInstantMix(itemId: String?, limit: Int) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        let request = Paths.getInstantMixFromItem(
            itemID: itemId,
            parameters: .init(
                userID: userId,
                limit: limit,
                fields: Self.defaultFields,
                enableImages: true,
                enableUserData: true
            )
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    // MARK: - Lyrics

    /// The lyrics for one item (`GET /Audio/{itemId}/Lyrics`), or `nil` when
    /// the server has none for it — which it answers with a 404 rather than an
    /// empty body. Any other failure throws.
    func lyrics(for item: BaseItemDto) async throws -> LyricDto? {
        guard let itemId = item.id else { throw JellyfinError.missingItemIdentifier }
        do {
            return try await apiClient.send(Paths.getLyrics(itemID: itemId)).value
        } catch APIError.unacceptableStatusCode(404) {
            return nil
        }
    }

    func getPlaylistItems(playlistId: String?) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        guard let playlistId else { throw JellyfinError.missingItemIdentifier }
        let request = Paths.getPlaylistItems(
            playlistID: playlistId,
            parameters: .init(
                userID: userId,
                fields: Self.defaultFields,
                enableImages: true,
                enableUserData: true
            )
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    /// An artist's albums, newest first. Backs artist downloads (which save
    /// each album as a normal album download) and CarPlay artist browsing.
    func albums(forArtistId artistId: String) async throws -> [BaseItemDto] {
        try await getItems(
            includeItemTypes: [.musicAlbum],
            recursive: true,
            sortBy: .productionYear,
            sortOrder: .descending,
            albumArtistIds: [artistId],
            limit: Self.maxCollectionTracks
        ).items ?? []
    }

    /// Albums by id. Batched like playlist additions, which also pass their
    /// ids as a query string. Backs playlist downloads, which fill their
    /// songs' album attribution — and learn each album's server-side song
    /// total — from the album items themselves.
    func albums(byIds ids: [String]) async throws -> [BaseItemDto] {
        var found: [BaseItemDto] = []
        for chunk in ids.chunked(into: Self.playlistBatchSize) {
            found.append(contentsOf: try await getItems(includeItemTypes: [.musicAlbum], ids: chunk).items ?? [])
        }
        return found
    }

    /// Tracks by id, in the order the ids were given. The server answers an
    /// ids query in its own order, so the result is re-sorted against the
    /// request — the caller's order is the whole point: it is the order the
    /// backend picked queue extensions in, which is the order they play in.
    /// Ids nothing resolves to are dropped rather than failing the batch.
    func tracks(byIds ids: [String]) async throws -> [BaseItemDto] {
        var found: [BaseItemDto] = []
        for chunk in ids.chunked(into: Self.playlistBatchSize) {
            found.append(contentsOf: try await getItems(includeItemTypes: [.audio], ids: chunk).items ?? [])
        }
        var byId: [String: BaseItemDto] = [:]
        for item in found {
            if let id = item.id { byId[id] = item }
        }
        return ids.compactMap { byId[$0] }
    }

    /// Resolves every audio track belonging to a collection item (album,
    /// artist, playlist or genre) in its natural playback order. An item that
    /// is already a track resolves to itself.
    func tracks(for item: BaseItemDto) async throws -> [BaseItemDto] {
        guard let itemId = item.id else { throw JellyfinError.missingItemIdentifier }
        switch item.itemType {
        case .audio:
            return [item]
        case .playlist:
            return try await getPlaylistItems(playlistId: itemId).items ?? []
        case .musicArtist:
            return try await getItems(
                includeItemTypes: [.audio],
                recursive: true,
                sortBy: .albumTrackOrder,
                sortOrder: .ascending,
                artistIds: [itemId],
                limit: Self.maxCollectionTracks
            ).items ?? []
        // Jellyfin labels genre entries `Genre` when they come from `/Genres`
        // and `MusicGenre` from the music-specific endpoints. They are the same
        // entity, so a genre filters tracks rather than parenting them.
        case let type? where type.isGenre:
            return try await getItems(
                includeItemTypes: [.audio],
                recursive: true,
                sortBy: .albumTrackOrder,
                sortOrder: .ascending,
                genreIds: [itemId],
                limit: Self.maxCollectionTracks
            ).items ?? []
        default:
            return try await getItems(
                parentId: itemId,
                includeItemTypes: [.audio],
                recursive: true,
                sortBy: .discAndTrack,
                sortOrder: .ascending,
                limit: Self.maxCollectionTracks
            ).items ?? []
        }
    }

    // MARK: - Playlists

    func getPlaylists() async throws -> [BaseItemDto] {
        try await getItems(
            includeItemTypes: [.playlist],
            mediaTypes: [.audio],
            recursive: true,
            sortBy: .sortName,
            sortOrder: .ascending,
            limit: Self.maxPlaylists,
            fields: [.etag]
        ).items ?? []
    }

    /// The owner isn't necessarily in the playlist's Shares. The user endpoint
    /// accounts for ownership as well as explicit shares, and returns 404 for
    /// someone who can only see the playlist because it's public.
    func canEditPlaylist(playlistId: String) async throws -> Bool {
        let userId = try requireUserId()
        do {
            let permission = try await apiClient.send(
                Paths.getPlaylistUser(playlistID: playlistId, userID: userId)
            ).value
            return permission.canEdit == true && permission.userID?.jellyfinID == userId.jellyfinID
        } catch APIError.unacceptableStatusCode(403), APIError.unacceptableStatusCode(404) {
            return false
        }
    }

    func isPlaylistPublic(playlistId: String) async throws -> Bool {
        let playlist = try await apiClient.send(Paths.getPlaylist(playlistID: playlistId)).value
        guard let isPublic = playlist.isOpenAccess else { throw URLError(.badServerResponse) }
        return isPublic
    }

    /// Omit the name, entries and per-user shares so Jellyfin preserves them.
    func setPlaylistPublic(playlistId: String, isPublic: Bool) async throws {
        try await apiClient.send(Paths.updatePlaylist(playlistID: playlistId, .init(isPublic: isPublic)))
    }

    func addItemsToPlaylist(playlistId: String?, itemIds: [String]) async throws {
        let userId = try requireUserId()
        guard let playlistId, !itemIds.isEmpty else { throw JellyfinError.missingItemIdentifier }
        for chunk in itemIds.chunked(into: Self.playlistBatchSize) {
            _ = try await apiClient.send(
                Paths.addItemToPlaylist(playlistID: playlistId, parameters: .init(ids: chunk, userID: userId))
            )
        }
    }

    func removeFromPlaylist(playlistId: String?, entryIds: [String]) async throws {
        guard let playlistId, !entryIds.isEmpty else { throw JellyfinError.missingItemIdentifier }
        _ = try await apiClient.send(
            Paths.removeItemFromPlaylist(playlistID: playlistId, entryIDs: entryIds)
        )
    }

    /// Moves a playlist entry to a new position
    /// (`POST /Playlists/{id}/Items/{entryId}/Move/{index}`). The identifier is
    /// the entry's `playlistItemID` — the same one removal takes — not the
    /// track id.
    func moveItemInPlaylist(playlistId: String?, entryId: String, to index: Int) async throws {
        guard let playlistId, !entryId.isEmpty else { throw JellyfinError.missingItemIdentifier }
        _ = try await apiClient.send(
            Paths.moveItem(playlistID: playlistId, itemID: entryId, newIndex: index)
        )
    }

    /// Creates a new audio playlist seeded with `itemIds` and returns its id.
    @discardableResult
    func createPlaylist(name: String, itemIds: [String], isPublic: Bool = false) async throws -> String {
        let userId = try requireUserId()
        let seed = Array(itemIds.prefix(Self.playlistBatchSize))
        let body = JellyfinAPI.CreatePlaylistDto(
            ids: seed.isEmpty ? nil : seed,
            isPublic: isPublic,
            mediaType: .audio,
            name: name,
            userID: userId
        )
        let result = try await apiClient.send(Paths.createPlaylist(body)).value
        guard let playlistId = result.id else { throw JellyfinError.missingItemIdentifier }
        let remaining = Array(itemIds.dropFirst(seed.count))
        if !remaining.isEmpty {
            try await addItemsToPlaylist(playlistId: playlistId, itemIds: remaining)
        }
        return playlistId
    }

    /// Deletes a playlist from the server's library.
    func deletePlaylist(playlistId: String) async throws {
        _ = try await apiClient.send(Paths.deleteItem(itemID: playlistId))
    }

    // MARK: - Favourites

    /// A missing item or an omitted favourite flag is not a negative answer.
    /// Only ask for the items the app has a newer value for than the queue.
    func favouriteStates(for ids: [String]) async throws -> [String: Bool] {
        let userID = try requireUserId()
        var states: [String: Bool] = [:]
        for batch in ids.chunked(into: Self.playlistBatchSize) {
            try Task.checkCancellation()
            let request = Paths.getItems(parameters: .init(
                userID: userID, enableUserData: true, ids: batch,
                enableTotalRecordCount: false, enableImages: false
            ))
            let result = try await apiClient.send(request).value
            for item in result.items ?? [] {
                if let id = item.id, let value = item.userData?.isFavorite {
                    states[id.jellyfinID] = value
                }
            }
        }
        return states
    }

    func setFavourite(itemId: String?, isFavorite: Bool) async throws {
        let userId = try requireUserId()
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        if isFavorite {
            _ = try await apiClient.send(Paths.markFavoriteItem(itemID: itemId, userID: userId))
        } else {
            _ = try await apiClient.send(Paths.unmarkFavoriteItem(itemID: itemId, userID: userId))
        }
    }

    // MARK: - Playback reporting

    func reportPlaybackStart(_ info: PlaybackStateInfo) async throws {
        try await apiClient.send(Paths.reportPlaybackStart(info))
    }

    func reportPlaybackProgress(_ info: PlaybackStateInfo) async throws {
        try await apiClient.send(Paths.reportPlaybackProgress(info))
    }

    func reportPlaybackStopped(_ info: PlaybackStopInfo) async throws {
        try await apiClient.send(Paths.reportPlaybackStopped(info))
    }

    // MARK: - URL builders

    func streamURL(
        itemId: String?,
        mediaSourceId: String?,
        playSessionId: String? = nil,
        bitrateLimit: Int? = nil
    ) throws -> URL {
        guard !policy.isBrowseOnly else { throw JellyfinError.playbackDisabled }
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        let request = Paths.getAudioStream(
            itemID: itemId,
            parameters: .init(
                isStatic: true,
                playSessionID: playSessionId,
                mediaSourceID: mediaSourceId,
                deviceID: deviceInfo.deviceId,
                allowAudioStreamCopy: true,
                audioBitRate: policy.requiresNativePlayback ? nil : bitrateLimit
            )
        )
        return try authenticatedMediaURL(for: request)
    }

    /// Jellyfin checks the user's download permission on this endpoint, even
    /// when the same track is available for streaming.
    func downloadURL(itemId: String?) throws -> URL {
        guard policy.canDownload else { throw JellyfinError.downloadsDisabled }
        guard let itemId else { throw JellyfinError.missingItemIdentifier }
        return try authenticatedMediaURL(for: Paths.getDownload(itemID: itemId))
    }

    private func authenticatedMediaURL(for request: Request<Data>) throws -> URL {
        guard let url = apiClient.url(with: request, queryAPIKey: true) else {
            throw JellyfinError.invalidMediaURL
        }
        return url
    }

    /// An item image URL. It deliberately carries no access token: Jellyfin
    /// serves images without authentication, and these URLs are handed to Siri
    /// and Shortcuts, outside the app.
    func artworkURL(
        itemId: String?,
        tag: String? = nil,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        quality: Int = 90,
        type: JellyfinAPI.ImageType = .primary
    ) -> URL? {
        guard let itemId else { return nil }
        let request = Paths.getItemImage(
            itemID: itemId,
            imageType: type.rawValue,
            parameters: .init(
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                quality: quality,
                tag: tag,
                format: .jpg
            )
        )
        return apiClient.url(with: request)
    }

    /// Artwork for an item at `size` pixels on its longest side, or — with no
    /// size — the server's original, uncapped. The fallback chain is the same
    /// either way: the item's own primary image, its album's, then a tagless
    /// request for container types.
    func artworkURL(for item: BaseItemDto, size: Int? = nil) -> URL? {
        if let tag = item.primaryImageTag {
            return artworkURL(itemId: item.id, tag: tag, maxWidth: size, maxHeight: size)
        }
        if let albumId = item.albumID, let tag = item.albumPrimaryImageTag {
            return artworkURL(itemId: albumId, tag: tag, maxWidth: size, maxHeight: size)
        }
        switch item.itemType {
        case .musicAlbum, .musicArtist, .playlist:
            return artworkURL(itemId: item.id, maxWidth: size, maxHeight: size)
        case let type? where type.isGenre:
            return artworkURL(itemId: item.id, maxWidth: size, maxHeight: size)
        default:
            return nil
        }
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, count > size else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}
