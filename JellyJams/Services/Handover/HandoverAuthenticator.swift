import Foundation

/// Verifies the access tokens other devices present to the handover API,
/// caching the server's answer briefly so a five-second poll does not become
/// a five-second `/Users/Me` round trip. The validator is injected: the app
/// asks its own Jellyfin server, tests answer from a stub.
///
/// Failures throw rather than answering nil — an unreachable server must
/// fail closed (503), distinct from a token the server actively rejects
/// (nil → 401).
actor HandoverAuthenticator {
    private let validate: @Sendable (String) async throws -> String?
    private let ttl: TimeInterval
    private var cache: [String: (userId: String, expires: Date)] = [:]

    init(ttl: TimeInterval = 300, validate: @escaping @Sendable (String) async throws -> String?) {
        self.ttl = ttl
        self.validate = validate
    }

    func userId(forToken token: String) async throws -> String? {
        if let hit = cache[token], hit.expires > Date() {
            return hit.userId
        }
        let userId = try await validate(token)
        if let userId {
            cache[token] = (userId, Date().addingTimeInterval(ttl))
        }
        return userId
    }
}
