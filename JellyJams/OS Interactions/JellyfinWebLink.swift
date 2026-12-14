import Foundation

/// A link into the Jellyfin web client: an item's details page,
/// `<serverURL>/web/index.html#!/details?id=<itemId>&serverId=<serverId>` —
/// the same shape the web app's own Copy Link action produces. Unlike
/// ``ItemLink`` it needs no app installed: it opens in any browser signed
/// in to the server, which makes it the share choice for recipients who
/// don't use Jelly Jams.
enum JellyfinWebLink {
    /// The web client's details route for one item. The route and its
    /// parameters live in the fragment — the web app is a single-page app
    /// that routes client-side, so the server only ever serves index.html.
    static func itemURL(serverURL: URL, serverId: String, itemId: String) -> URL? {
        var components = URLComponents(
            url: serverURL.appendingPathComponent("web/index.html"),
            resolvingAgainstBaseURL: false
        )
        components?.fragment = "!/details?id=\(itemId)&serverId=\(serverId)"
        return components?.url
    }
}
