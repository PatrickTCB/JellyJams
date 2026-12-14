import Foundation

/// A parsed `jellyjams://` link: `jellyjams://<serverId>/<itemId>`, with an
/// optional `?startplayback=true` asking for the item to play rather than
/// open. The server id names the Jellyfin server the item belongs to, so a
/// link only opens on a device signed in to that same server — item ids are
/// server-local, and a playlist another user owns may not be visible even
/// there (see ``LinkRouter``).
///
/// Parsing is deliberately strict about shape and lenient about spelling:
/// the scheme and the flag's name and value are matched case-insensitively,
/// a trailing slash is tolerated, and unknown query items are ignored. Only
/// the literal value `true` starts playback — `false`, a bare flag, anything
/// else or no flag at all all mean "open the item".
struct ItemLink: Equatable, Sendable {
    static let scheme = "jellyjams"

    let serverId: String
    let itemId: String
    let startPlayback: Bool

    /// Builds a link to share. The ids come from the signed-in server, so
    /// they are the same non-empty identifiers ``init(url:)`` accepts.
    init(serverId: String, itemId: String, startPlayback: Bool = false) {
        self.serverId = serverId
        self.itemId = itemId
        self.startPlayback = startPlayback
    }

    /// The link in URL form — the inverse of ``init(url:)``: parsing this
    /// reproduces the same link. Nil only for ids a URL cannot carry (an
    /// empty server id leaves no host).
    var url: URL? {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = serverId
        components.path = "/\(itemId)"
        if startPlayback {
            components.queryItems = [URLQueryItem(name: "startplayback", value: "true")]
        }
        return components.url
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let serverId = url.host(percentEncoded: false), !serverId.isEmpty
        else { return nil }

        // Exactly one path component: the item id. `pathComponents` keeps a
        // leading "/" (and a trailing one for a trailing slash), so the
        // separators are dropped before counting.
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 1, let itemId = components.first, !itemId.isEmpty else { return nil }

        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let flag = query.first { $0.name.lowercased() == "startplayback" }?.value
        self.serverId = serverId
        self.itemId = itemId
        self.startPlayback = flag?.lowercased() == "true"
    }
}
