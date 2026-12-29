import Foundation

/// The Jellyfin sign-in, as the Jelly Jams Backend needs to receive it.
///
/// The app never hands the backend its access token: registration runs
/// through Quick Connect, where the user types a code on their Jellyfin
/// server and the backend earns its own token from the server directly.
/// What the backend needs is only who the account is and where its server
/// lives.
struct JellyfinAccount: Sendable, Equatable {
    let userName: String
    let userID: String
    /// The base URL of the Jellyfin server, without a trailing slash.
    let jellyfinHost: URL
}

/// The backend's answer to `POST /register` and `GET /verify` — and to
/// their undo, `DELETE /delete-me`, which answers the same shape with
/// `saved` and `inProgress` false to say the account is off the books.
///
/// The field names are capitalised because that is how the backend writes
/// them; the coding keys translate. 
struct BackendRegistration: Codable, Sendable, Equatable {
    let user: String
    /// Whether this registration created the account or refreshed an
    /// existing one. The backend answers 200 for a known user and 201 for a
    /// new one; both are success.
    let created: Bool
    /// Whether the account is fully on the backend's books: Quick Connect
    /// done, the backend's own token saved, and the features live.
    let saved: Bool
    /// Whether a Quick Connect flow is running for this account — the code
    /// beside it is still waiting to be typed on the Jellyfin server.
    let inProgress: Bool
    /// The Quick Connect code the user types on their Jellyfin server while
    /// `inProgress` says the flow is live; empty otherwise.
    let code: String
    /// The ending the backend gives the mixtape playlists it builds — what
    /// the app tells mixtapes apart by.
    let playlistSuffix: String
    // The backend can generate a playlist for all users based
    // on the listening and favourites of all users
    let serverPlaylist: String

    private enum CodingKeys: String, CodingKey {
        case user = "User"
        case created = "Created"
        case saved = "Saved"
        case inProgress = "InProgress"
        case code = "Code"
        case playlistSuffix = "PlaylistSuffix"
        case serverPlaylist = "ServerPlaylist"
    }
}

/// The backend's answer about one account's Server Playlist membership.
///
/// Unlike `/register`, this model's fields arrive lower-cased-first, so the
/// default coding keys fit as they are.
struct BackendSharedPlaylist: Codable, Sendable, Equatable {
    let id: String
    let inServerPlaylist: Bool
}

/// The repeat limits the backend applies to one account's tapes: the most
/// tracks from a single album, and from a single artist, that may share a
/// generated mixtape.
///
/// Like ``BackendSharedPlaylist``, this model's fields arrive lower-cased
/// first, so the default coding keys fit as they are. An account that has
/// never set limits is answered with the backend's own defaults — album 3,
/// artist 5 — so there is no first-read mystery for the app to paper over.
struct BackendLimits: Codable, Sendable, Equatable {
    let id: String
    let sameAlbumLimit: Int
    let sameArtistLimit: Int
}

/// The backend's answer to `POST /ban` and `DELETE /ban`.
///
/// On a ban, `Success` says it was recorded just now and `AlreadyBanned` that
/// it was already on the books; on an unban, `AlreadyBanned` reports whether
/// the item had been banned. Either way the app reads the answer only for
/// success. The echo in `Items` carries the one affected item under its type;
/// the bans screen reads the whole list from ``BackendBans`` instead of
/// leaning on this echo.
struct BackendBan: Codable, Sendable, Equatable {
    let success: Bool
    let alreadyBanned: Bool

    private enum CodingKeys: String, CodingKey {
        case success = "Success"
        case alreadyBanned = "AlreadyBanned"
    }
}

/// The banned items as `GET /bans` sorts them: three lists, by the kind of
/// Jellyfin item that was banned.
///
/// `Items` keys each category by its Jellyfin type name — `MusicArtist`,
/// `MusicAlbum`, `Audio` — and the entries are complete server DTOs, the
/// backend having fetched each ban from the user's own server; they arrive
/// as the app's own ``BaseItemDto``. A kind nobody has banned simply has no
/// entry in the dictionary. Other keys (a genre ban, say) are ignored: the
/// app's screens and menus only reach songs, albums and artists, so there
/// is nothing to show or unbannable from here for anything else.
struct BackendBans: Decodable, Sendable, Equatable {
    let artists: [BaseItemDto]
    let albums: [BaseItemDto]
    let songs: [BaseItemDto]

    init(artists: [BaseItemDto] = [], albums: [BaseItemDto] = [], songs: [BaseItemDto] = []) {
        self.artists = artists
        self.albums = albums
        self.songs = songs
    }

    private enum CodingKeys: String, CodingKey {
        case items = "Items"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let items = try container.decodeIfPresent([String: [BaseItemDto]].self, forKey: .items) ?? [:]
        artists = items["MusicArtist"] ?? []
        albums = items["MusicAlbum"] ?? []
        songs = items["Audio"] ?? []
    }
}

/// One tape the backend has been told to build: the recipe `GET /tapes`
/// answers with, and what the composer and the configured-tapes sheet show.
///
/// The four source switches arrive as the strings the backend stores them
/// as — lower-cased `"true"` and `"false"`, which is the shape its builder
/// reads back and compares against — and FastAPI's response model fills
/// every field, so the reader takes the contract as it is rather than
/// fishing for spellings this service never wrote.
struct BackendMixtape: Decodable, Sendable, Equatable {
    let name: String
    let usesRecents: Bool
    let usesFavourites: Bool
    let usesFingerprint: Bool
    let usesFreshAlchemy: Bool
    let alchemyPercent: Int
    let songCount: Int

    private enum CodingKeys: String, CodingKey {
        case name
        case recents
        case favourites
        case fingerprint
        case freshAlchemy
        case alchemyPercent
        case songCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        usesRecents = try Self.switchedOn(container, .recents)
        usesFavourites = try Self.switchedOn(container, .favourites)
        usesFingerprint = try Self.switchedOn(container, .fingerprint)
        usesFreshAlchemy = try Self.switchedOn(container, .freshAlchemy)
        alchemyPercent = try container.decode(Int.self, forKey: .alchemyPercent)
        songCount = try container.decode(Int.self, forKey: .songCount)
    }

    /// Whether a switch is on, read from the stored string the backend
    /// answers with.
    private static func switchedOn(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Bool {
        try container.decode(String.self, forKey: key) == "true"
    }
}

/// The whole `GET /tapes` answer. The `User` echo is dropped: the sheet
/// shows the account's own tapes and already knows whose they are.
struct BackendTapes: Decodable, Sendable, Equatable {
    let tapes: [BackendMixtape]

    private enum CodingKeys: String, CodingKey {
        case tapes = "Playlists"
    }

    init(tapes: [BackendMixtape] = []) {
        self.tapes = tapes
    }
}

/// A tape to ask the backend to build, as the composer form settles it.
struct BackendTapeDraft: Sendable, Equatable {
    var name: String
    var recents: Bool
    var favourites: Bool
    var fingerprint: Bool
    var freshAlchemy: Bool
    var alchemyPercent: Int
    var songCount: Int

    /// The least a tape needs to be worth sending: a name to build under,
    /// and songs to build of. The backend takes any integers it is handed,
    /// so the form's numbers are checked here rather than trusted there —
    /// a zero-song tape is a recipe for nothing.
    var isSendable: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (0...100).contains(alchemyPercent)
            && songCount >= 1
    }
}

/// The backend's answer to a `POST /new-tape`.
///
/// `Created` says the recipe is on the books; `Updated` says it replaced a
/// same-named one rather than joining fresh company — the backend deletes
/// and rewrites either way, and the tape itself lands in the library when
/// the builder next runs, not in this answer.
struct BackendTapeCreated: Decodable, Sendable, Equatable {
    let created: Bool
    let updated: Bool
    let tape: BackendMixtape

    private enum CodingKeys: String, CodingKey {
        case created = "Created"
        case updated = "Updated"
        case tape = "Details"
    }
}

/// The backend's answer to a `DELETE /delete-tape` — which tape came off
/// the books. The row has already left the app's list by the time this
/// arrives, so the echo is confirmation, not news.
struct BackendTapeDeleted: Decodable, Sendable, Equatable {
    let deleted: Bool
    let name: String

    private enum CodingKeys: String, CodingKey {
        case deleted = "Deleted"
        case name = "Name"
    }
}

/// The backend's answer to the song-picking endpoints — both queue
/// extensions and `/text-to-tunes`: the ids of the tracks it chose, in the
/// order they should play, and how many that is.
///
/// The field names are capitalised because that is how the backend writes
/// them. `Count` always agrees with the list beside it — the backend fills
/// both from the same songs — so the app reads the list and treats the count
/// as confirmation, not as a second source of truth.
struct BackendExtendedQueue: Decodable, Sendable, Equatable {
    let newTrackIDs: [String]
    let count: Int

    private enum CodingKeys: String, CodingKey {
        case newTrackIDs = "NewTrackIDs"
        case count = "Count"
    }
}

/// The backend's answer to `GET /lyric-search`: the ids of the songs whose
/// lyrics match the term, best match first, and how many that is.
///
/// Like ``BackendExtendedQueue``, the field names are capitalised because
/// that is how the backend writes them, and `Count` always agrees with the
/// list beside it — the app reads the list and treats the count as
/// confirmation, not as a second source of truth.
struct BackendLyricSearch: Decodable, Sendable, Equatable {
    let matchingTrackIDs: [String]
    let count: Int

    private enum CodingKeys: String, CodingKey {
        case matchingTrackIDs = "MatchingTrackIDs"
        case count = "Count"
    }
}

/// The kinds of item `GET /similar` can find neighbours for, as the
/// backend spells them in its `type` parameter.
///
/// The backend also accepts `song`, but the app has no song-kind similar
/// lookup — its screens ask for albums and artists only — so that case is
/// not modelled.
enum BackendSimilarType: String, Sendable {
    case album
    case artist
}

/// The backend's answer to `GET /similar`: the ids of the items its
/// similarity engine ranked as closest to the one asked about, best match
/// first, and how many that is.
///
/// The field names are capitalised because that is how the backend writes
/// them; the coding keys translate. The answer always carries all three of
/// the backend's id lists, but only the one the request's `type` named is
/// filled — the song list arrives empty for every call the app makes, so it
/// is read past rather than modelled. `Count` always agrees with the filled
/// list, so the app reads the list and treats the count as confirmation.
struct BackendSimilarItems: Decodable, Sendable, Equatable {
    let matchingAlbumIDs: [String]
    let matchingArtistIDs: [String]
    let count: Int

    private enum CodingKeys: String, CodingKey {
        case matchingAlbumIDs = "MatchingAlbumIDs"
        case matchingArtistIDs = "MatchingArtistIDs"
        case count = "Count"
    }
}

/// The backend and the account to speak as — every endpoint but `/ping`
/// keys off the registered `userID`, so a request needs both halves.
///
/// The state is taken as inputs rather than read from the app's graph, so
/// a view can pass the environment it is already holding and a test can
/// pass whatever it likes.
struct BackendDestination: Sendable {
    let backend: JellyJamsBackend
    let userID: String

    init(backend: JellyJamsBackend, userID: String) {
        self.backend = backend
        self.userID = userID
    }

    /// The destination the given settings describe — nil when there is no
    /// backend address to talk to, or no signed-in user to speak as.
    init?(address: String, deviceInfo: DeviceInfo, userID: String?) {
        guard let backend = JellyJamsBackend.configured(address: address, deviceInfo: deviceInfo),
              let userID
        else { return nil }
        self.init(backend: backend, userID: userID)
    }

    /// The destination as `AppServices` currently knows it. Siri has no
    /// environment to read, which is what this is for.
    @MainActor
    static func current() -> BackendDestination? {
        let services = AppServices.shared
        return BackendDestination(
            address: services.preferences.jellyJamsBackendAddress,
            deviceInfo: services.session.deviceInfo,
            userID: services.session.currentUser?.id
        )
    }
}

enum BackendError: LocalizedError, Sendable, Equatable {
    case invalidServerURL
    case notSignedIn
    case rejected(status: Int, detail: String?)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "The backend server address is not valid."
        case .notSignedIn:
            return "The Jelly Jams Backend works through your Jellyfin sign-in, so you need to be signed in first."
        case .rejected(let status, let detail):
            if let detail, !detail.isEmpty {
                return "The backend refused the request (\(status)): \(detail)"
            }
            return "The backend refused the request (status \(status))."
        }
    }

    /// Whether this is `/verify`'s 400 — "nothing is pending": the Quick
    /// Connect flow expired before the code was typed, or no Sign In ever
    /// ran against this backend, including from any other device. The
    /// sheet answers a 400 about its own flow with a local sign-out rather
    /// than a failure line, because there is no flow left for a Verify to
    /// retry; a Verify that never started a flow here reads it as "this
    /// backend doesn't know the account" and leaves the memory alone.
    var isQuickConnectExpired: Bool {
        if case .rejected(status: 400, _) = self { return true }
        return false
    }
}

/// App-level access to the Jelly Jams Backend — the companion service for
/// the app, whose features so far are building Mixtapes, the Server Playlist,
/// taking bans, extending running queues, turning free text into a queue of
/// songs, and matching songs by their lyrics.
///
/// Every endpoint but `/ping` keys off the signed-in account's `userID`,
/// so registration is the seam the rest of the integration grows
/// from — the app is not a backend account until a Verify says so.
final class JellyJamsBackend: Sendable {
    let baseURL: URL
    private let session: URLSession

    init(
        baseURL: URL,
        deviceInfo: DeviceInfo,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL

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
        JellyfinService.registerAuditProtocol(in: networkConfiguration)

        session = URLSession(configuration: networkConfiguration)
    }

    /// Normalises a typed-in backend address: trims whitespace, adds a
    /// scheme if missing, and removes trailing slashes.
    ///
    /// The default scheme is `https`, unlike Jellyfin's LAN-facing `http`
    /// default: the backend is an internet service by design, and someone
    /// running one on their LAN can type the scheme themselves.
    static func normalizeAddress(_ raw: String) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw BackendError.invalidServerURL }
        if !text.contains("://") { text = "https://" + text }

        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw BackendError.invalidServerURL
        }

        components.scheme = scheme
        while components.path.hasSuffix("/") { components.path.removeLast() }

        guard let url = components.url else { throw BackendError.invalidServerURL }
        return url
    }

    /// A client for the address the settings hold — nil when there is none,
    /// or the text will not parse. Every screen that only *uses* the
    /// backend asks here instead of re-doing the normalisation dance; a
    /// refusal's *why* (no address, bad address) is for the settings sheet,
    /// which reads the raw text beside this to say it.
    static func configured(address: String, deviceInfo: DeviceInfo) -> JellyJamsBackend? {
        guard let url = try? normalizeAddress(address) else { return nil }
        return JellyJamsBackend(baseURL: url, deviceInfo: deviceInfo)
    }

    /// `POST /register` — start (or restart) the sign-in flow for this
    /// account: the backend opens a Quick Connect session on the Jellyfin
    /// server and answers with the code the user must type there.
    ///
    /// Nothing is saved by this call: the backend earns its own token
    /// through Quick Connect while the user works on the server's web page,
    /// and the account only reaches the books once ``verify(userID:)``
    /// reports it saved. The code carries a short life, so a flow that goes
    /// stale is simply restarted.
    ///
    /// The name and server ride as form fields in the request body — out
    /// of any URL that might get logged — because the backend never takes
    /// the app's token anymore.
    func register(_ account: JellyfinAccount) async throws -> BackendRegistration {
        let data = try await perform(.post, path: "register", formFields: accountParameters(account))
        return try JSONDecoder().decode(BackendRegistration.self, from: data)
    }

    /// `GET /verify` — whether this account is on the backend's books, and if
    /// not, where its Quick Connect flow got to.
    ///
    /// A 200 with `saved` true and `inProgress` false means the account is
    /// on the books with the backend's own token — whether the flow was
    /// finished from this device or another one; this call is how a fresh
    /// install adopts a backend that already knows the account. A 200 with
    /// `inProgress` true means a flow is still waiting on the user (or not
    /// finished correctly), and the answer's `code` is the one waiting on
    /// the server. A 400 means the backend has no account and no flow for
    /// this user.
    func verify(userID: String) async throws -> BackendRegistration {
        let data = try await perform(
            .get,
            path: "verify",
            queryItems: [URLQueryItem(name: "userID", value: userID)]
        )
        return try JSONDecoder().decode(BackendRegistration.self, from: data)
    }

    /// `DELETE /delete-me` — the undo of ``register(_:)``: hand the same
    /// identity back and the backend deletes the account, along with
    /// everything it holds for it — the tape recipes, the bans, the Server
    /// Playlist membership. The identity rides the query string as the
    /// registration's form fields do; the token stays on the backend, where
    /// Quick Connect left it, and is what the Jellyfin check reads before
    /// anything is deleted.
    ///
    /// The answer is the registration's own shape with `saved` false, and an
    /// account the backend never had answers the same way — the state asked
    /// for already holds, so a repeated sign-out reads as the success it is
    /// rather than a failure.
    func deleteAccount(_ account: JellyfinAccount) async throws -> BackendRegistration {
        let data = try await perform(.delete, path: "delete-me", queryItems: accountParameters(account))
        return try JSONDecoder().decode(BackendRegistration.self, from: data)
    }

    /// The three identity fields the account endpoints ride with — the
    /// backend knows the token already, from Quick Connect, and checks it
    /// against the Jellyfin server before it deletes anything.
    private func accountParameters(_ account: JellyfinAccount) -> [URLQueryItem] {
        [
            URLQueryItem(name: "userName", value: account.userName),
            URLQueryItem(name: "userID", value: account.userID),
            URLQueryItem(name: "jellyfinHost", value: account.jellyfinHost.absoluteString),
        ]
    }

    /// `GET /ping` — is this backend instance awake?
    ///
    /// Only the status is of interest: it answers 200 or it does not, and
    /// the settings sheet gates its feature switches on "it does". The
    /// body (a `PingPong`) is read and discarded.
    func ping() async throws {
        _ = try await perform(.get, path: "ping")
    }

    // MARK: - Server Playlist

    /// `GET /server-playlist` — whether this account is in the blend right now.
    ///
    /// The backend answers a read with 201 (it was copied from the write
    /// endpoints); any 2xx is success as far as the app is concerned.
    func serverPlaylistStatus(userID: String) async throws -> BackendSharedPlaylist {
        let data = try await perform(.get, path: "server-playlist", queryItems: serverPlaylistParameters(userID: userID))
        return try JSONDecoder().decode(BackendSharedPlaylist.self, from: data)
    }

    /// `POST /server-playlist` — join the blend, and the shared playlist that
    /// comes from it being built out of every member's listening.
    func joinServerPlaylist(userID: String) async throws -> BackendSharedPlaylist {
        let data = try await perform(.post, path: "server-playlist", formFields: serverPlaylistParameters(userID: userID))
        return try JSONDecoder().decode(BackendSharedPlaylist.self, from: data)
    }

    /// `DELETE /server-playlist` — leave the blend.
    func leaveServerPlaylist(userID: String) async throws -> BackendSharedPlaylist {
        let data = try await perform(.delete, path: "server-playlist", queryItems: serverPlaylistParameters(userID: userID))
        return try JSONDecoder().decode(BackendSharedPlaylist.self, from: data)
    }

    private func serverPlaylistParameters(userID: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "userID", value: userID)
        ]
    }

    // MARK: - Repeat limits

    /// `GET /limits` — the repeat limits the backend keeps for this
    /// account: how many tracks from one album, and from one artist, may
    /// share a generated mixtape.
    ///
    /// An account that never set limits is answered with the backend's own
    /// defaults — album 3, artist 5 — rather than zeros, and the read
    /// comes back 201 like the blend status: copied from the write
    /// endpoint, so any 2xx is success as far as the app is concerned.
    func limits(userID: String) async throws -> BackendLimits {
        let data = try await perform(
            .get,
            path: "limits",
            queryItems: [URLQueryItem(name: "userID", value: userID)]
        )
        return try JSONDecoder().decode(BackendLimits.self, from: data)
    }

    /// `POST /limits` — the pair of limits to keep for this account. The
    /// backend always takes both numbers, so the number that did not
    /// change rides along as it was remembered; the integers travel as
    /// text, like every form field. The answer is what the
    /// backend stored — clamped on read — so the app learns the standing
    /// numbers rather than assuming them.
    func setLimits(
        userID: String,
        sameAlbumLimit: Int,
        sameArtistLimit: Int
    ) async throws -> BackendLimits {
        let data = try await perform(
            .post,
            path: "limits",
            formFields: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "sameAlbumLimit", value: String(sameAlbumLimit)),
                URLQueryItem(name: "sameArtistLimit", value: String(sameArtistLimit)),
            ]
        )
        return try JSONDecoder().decode(BackendLimits.self, from: data)
    }

    // MARK: - Bans

    /// `POST /ban` — tell the backend to keep one item out of every playlist
    /// it generates for this user.
    ///
    /// The endpoint takes a bare Jellyfin item id and works out the kind for
    /// itself: stored bans are matched against the ids each candidate song
    /// carries — the song's own, its album's, its artists', its genres' — so
    /// a song, album or artist id bans exactly what it names, and the app
    /// never resolves a collection into song ids just to keep it out.
    func ban(userID: String, itemID: String) async throws -> BackendBan {
        let data = try await perform(
            .post,
            path: "ban",
            formFields: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "itemID", value: itemID),
            ]
        )
        return try JSONDecoder().decode(BackendBan.self, from: data)
    }

    /// `GET /bans` — everything the backend currently keeps out of the
    /// playlists it generates for this user, sorted into banned artists,
    /// albums and songs.
    func bans(userID: String) async throws -> BackendBans {
        let data = try await perform(
            .get,
            path: "bans",
            queryItems: [URLQueryItem(name: "userID", value: userID)]
        )
        return try Self.itemsDecoder().decode(BackendBans.self, from: data)
    }

    /// `DELETE /ban` — undo one ban, keyed on the item id it was made with.
    ///
    /// The backend answers whether the item had been banned (`AlreadyBanned`)
    /// and echoes it one more time; the app has already taken the row out of
    /// its own list, so the echo is read for success and discarded.
    func unban(userID: String, itemID: String) async throws -> BackendBan {
        let data = try await perform(
            .delete,
            path: "ban",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "itemID", value: itemID),
            ]
        )
        return try JSONDecoder().decode(BackendBan.self, from: data)
    }

    /// `DELETE /reset-bans` — undo every ban the user has, in one sweep.
    ///
    /// Success is the status: the cleared list is whatever the screen reads
    /// back from `GET /bans` next time it opens.
    func resetBans(userID: String) async throws {
        _ = try await perform(
            .delete,
            path: "reset-bans",
            queryItems: [URLQueryItem(name: "userID", value: userID)]
        )
    }

    // MARK: - Mixtapes

    /// `GET /tapes` — the tapes this account has set up: the recipes the
    /// builder turns into playlists, not the playlists themselves (those
    /// live in the library, where the Mixtapes screen lists them).
    func tapes(userID: String) async throws -> BackendTapes {
        let data = try await perform(
            .get,
            path: "tapes",
            queryItems: [URLQueryItem(name: "userID", value: userID)]
        )
        return try JSONDecoder().decode(BackendTapes.self, from: data)
    }

    /// `POST /new-tape` — set a tape up (or re-set one under a name the
    /// account already uses, which the backend takes as a rewrite).
    ///
    /// The switches travel as `"true"`/`"false"` because FastAPI parses its
    /// booleans from text; the name carries whatever punctuation the user
    /// typed, and the form body escapes all of it.
    func createTape(_ draft: BackendTapeDraft, userID: String) async throws -> BackendTapeCreated {
        let trimmed = BackendTapeDraft(
            name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            recents: draft.recents,
            favourites: draft.favourites,
            fingerprint: draft.fingerprint,
            freshAlchemy: draft.freshAlchemy,
            alchemyPercent: draft.alchemyPercent,
            songCount: draft.songCount
        )
        let data = try await perform(
            .post,
            path: "new-tape",
            formFields: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "name", value: trimmed.name),
                URLQueryItem(name: "recents", value: trimmed.recents ? "true" : "false"),
                URLQueryItem(name: "favourites", value: trimmed.favourites ? "true" : "false"),
                URLQueryItem(name: "fingerprint", value: trimmed.fingerprint ? "true" : "false"),
                URLQueryItem(name: "alchemyPercent", value: String(trimmed.alchemyPercent)),
                URLQueryItem(name: "freshAlchemy", value: trimmed.freshAlchemy ? "true" : "false"),
                URLQueryItem(name: "songCount", value: String(trimmed.songCount)),
            ]
        )
        return try JSONDecoder().decode(BackendTapeCreated.self, from: data)
    }

    /// `DELETE /delete-tape` — take a tape's recipe off the backend's
    /// books, so the builder stops rebuilding it. The playlist it last
    /// wrote stays in the library until the custodian clears it or the
    /// user does; the recipe, which is what the tapes sheet shows, is
    /// what this deletes. The name is matched exactly as stored — without
    /// the suffix — so the row on screen is the name to send.
    ///
    /// A name the backend no longer has answers 404. Callers deleting
    /// optimistically read that as the state they asked for rather than a
    /// failure to roll back.
    func deleteTape(name: String, userID: String) async throws -> BackendTapeDeleted {
        let data = try await perform(
            .delete,
            path: "delete-tape",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "name", value: name),
            ]
        )
        return try JSONDecoder().decode(BackendTapeDeleted.self, from: data)
    }

    // MARK: - Infinite Queue

    /// `GET /extend-queue` — the tracks to append to a queue that is running
    /// short, chosen by the backend's alchemy from the songs handed over.
    ///
    /// The existing queue travels as one `existingQueue` query parameter
    /// formatted as a normal comma-separated string — the Jellyfin item ids
    /// joined in order — because a GET has no payload of its own to carry
    /// them in. An empty queue sends an empty value; an empty answer is
    /// possible and is not an error: there is simply nothing to append.
    func extendQueue(userID: String, existingQueue: [String]) async throws -> BackendExtendedQueue {
        let data = try await perform(
            .get,
            path: "extend-queue",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "existingQueue", value: existingQueue.joined(separator: ",")),
            ]
        )
        return try JSONDecoder().decode(BackendExtendedQueue.self, from: data)
    }

    /// `GET /extend-queue-by-album` — the tracks to append for a listener who
    /// is playing an album in track order and is about to run off its end.
    ///
    /// The backend works out what comes next itself: the album's artist's
    /// next release, or — keyed by the listen's own history — an album close
    /// to what the listen has covered so far, or — failing all of that —
    /// alchemy seeded from the album being listened to. The app names the
    /// album the queue currently ends with, and the listen's identity
    /// (`listeningSession`: the same id the handover advertisement publishes
    /// as `sid`), which the backend files the listen's albums under. A listen
    /// that crosses a relaunch or a device handover keeps one continuous
    /// history, because the id survives both.
    func extendQueueByAlbum(userID: String, currentAlbumID: String, listeningSession: String) async throws -> BackendExtendedQueue {
        let data = try await perform(
            .get,
            path: "extend-queue-by-album",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "currentAlbumID", value: currentAlbumID),
                URLQueryItem(name: "listeningSession", value: listeningSession),
            ]
        )
        return try JSONDecoder().decode(BackendExtendedQueue.self, from: data)
    }

    // MARK: - Text to Tunes

    /// `GET /text-to-tunes` — the songs matching a free-text description of
    /// what the listener wants to hear, like "Up tempo folk about Canada".
    ///
    /// The description travels verbatim as the `query` parameter, and
    /// `limit` caps how many songs the backend picks. The answer is the
    /// queue-extension shape — ids in the order they should play — because
    /// that is what it is: a backend pick over the user's library, resolved
    /// through the user's own Jellyfin server exactly like an extension.
    func textToTunes(userID: String, query: String, limit: Int) async throws -> BackendExtendedQueue {
        let data = try await perform(
            .get,
            path: "text-to-tunes",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
        return try JSONDecoder().decode(BackendExtendedQueue.self, from: data)
    }

    // MARK: - Lyric search

    /// `GET /lyric-search` — the songs whose lyrics match a search term,
    /// best match first.
    ///
    /// The term travels verbatim as the `query` parameter, and `limit` caps
    /// how many songs the backend returns. The answer is ids only — like the
    /// queue-extension endpoints — resolved through the user's own Jellyfin
    /// server by the caller.
    func lyricSearch(userID: String, query: String, limit: Int) async throws -> BackendLyricSearch {
        let data = try await perform(
            .get,
            path: "lyric-search",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
        return try JSONDecoder().decode(BackendLyricSearch.self, from: data)
    }

    // MARK: - Similar items

    /// `GET /similar` — the ids of the items the backend's similarity engine
    /// ranked as closest to `itemID`, best match first.
    ///
    /// The kind travels as the backend spells it in its `type` parameter, and
    /// `limit` caps how many neighbours the engine returns. The answer is ids
    /// only — like the queue-extension endpoints — so the caller resolves them
    /// through the user's own Jellyfin server; the backend has already filtered
    /// the account's bans out of the list. An empty answer is not an error:
    /// the engine may not have finished its initial scan, or there may truly
    /// be no matches.
    func similar(userID: String, itemID: String, type: BackendSimilarType, limit: Int) async throws -> BackendSimilarItems {
        let data = try await perform(
            .get,
            path: "similar",
            queryItems: [
                URLQueryItem(name: "userID", value: userID),
                URLQueryItem(name: "itemID", value: itemID),
                URLQueryItem(name: "type", value: type.rawValue),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
        return try JSONDecoder().decode(BackendSimilarItems.self, from: data)
    }

    // MARK: - The request plumbing

    /// A decoder for answers that carry whole Jellyfin items — the ban
    /// list today. Every item's timestamps arrive exactly as the user's
    /// server wrote them, and Jellyfin gives fractional seconds as many
    /// digits as it has non-zero ones: three, seven, none. The SDK's own
    /// parser (which it sets on every `JellyfinClient`) handles that with
    /// two forms; these are the same two, and a bare `JSONDecoder` would
    /// fail the whole read on the first date.
    private static func itemsDecoder() -> JSONDecoder {
        // `ISO8601DateFormatter` is not marked `Sendable`, but this pair
        // is built per decoder and a decoder decodes one document at a
        // time, so the closure's capture is safe whatever the annotation.
        struct Forms: @unchecked Sendable {
            let fractional = {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return formatter
            }()
            let plain = {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime]
                return formatter
            }()
        }
        let forms = Forms()

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = forms.fractional.date(from: text) ?? forms.plain.date(from: text) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Unrecognised date: \(text)"
                    )
                )
            }
            return date
        }
        return decoder
    }

    private enum Method: String {
        case get = "GET"
        case post = "POST"
        case delete = "DELETE"
    }

    /// One request against the backend: query items or form fields in, JSON
    /// out, with anything outside 2xx turned into a `BackendError` carrying
    /// the backend's own human-readable refusal when it bothers to send one.
    ///
    /// The GETs and DELETEs take their input in the query string; every
    /// POST is declared with FastAPI `Form` parameters: it reads an
    /// `application/x-www-form-urlencoded` body and ignores the query
    /// string entirely, so that input goes in `formFields`.
    private func perform(
        _ method: Method,
        path: String,
        queryItems: [URLQueryItem] = [],
        formFields: [URLQueryItem] = []
    ) async throws -> Data {
        var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
            // `URLComponents` leaves `+` bare, which the backend reads as a
            // space; spaces are already `%20`, so any `+` left is a literal.
            let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            components?.percentEncodedQuery = query
        }
        guard let url = components?.url else { throw BackendError.invalidServerURL }

        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        if !formFields.isEmpty {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formBody(formFields)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            var detail: String?
            if let errorBody = try? JSONDecoder().decode(BackendErrorResponse.self, from: data) {
                detail = errorBody.detail
            }
            throw BackendError.rejected(status: http.statusCode, detail: detail)
        }
        return data
    }

    /// Serialises fields as an `application/x-www-form-urlencoded` body, byte
    /// for byte the way a browser submits a form: ASCII letters, digits and
    /// `*-._` go as they are, a space as `+`, and every other UTF-8 byte is
    /// percent-encoded.
    ///
    /// The query string's encoding can't be borrowed: `URLComponents` leaves
    /// `+` bare, and a form parser reads that as a space — a name with one in
    /// it would arrive changed.
    private static func formBody(_ fields: [URLQueryItem]) -> Data {
        func encode(_ text: String) -> String {
            text.utf8.map { byte in
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"),
                     UInt8(ascii: "A")...UInt8(ascii: "Z"),
                     UInt8(ascii: "0")...UInt8(ascii: "9"),
                     UInt8(ascii: "*"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"):
                    String(UnicodeScalar(byte))
                case UInt8(ascii: " "):
                    "+"
                default:
                    String(format: "%%%02X", byte)
                }
            }
            .joined()
        }
        let pairs = fields.map { "\(encode($0.name))=\(encode($0.value ?? ""))" }
        return Data(pairs.joined(separator: "&").utf8)
    }
}

/// The body FastAPI sends with its error responses; its `detail` is written
/// for humans, so it is shown rather than the bare status code.
private struct BackendErrorResponse: Decodable {
    let detail: String?
}
