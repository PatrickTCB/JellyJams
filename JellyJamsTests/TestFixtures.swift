import Foundation
import JellyfinAPI
import Network
@testable import JellyJams

enum TestFixtures {
    static func item(
        id: String,
        name: String? = nil,
        type: ItemType = .audio
    ) -> BaseItemDto {
        BaseItemDto(id: id, name: name ?? id, type: type)
    }

    /// An item carrying the server's favourite flag, as a real fetch does. The
    /// plain ``item(id:name:type:)`` has no `userData` at all, which stands in
    /// for the far more common "not favourited" answer.
    static func item(
        id: String,
        name: String? = nil,
        type: ItemType = .audio,
        isFavourite: Bool
    ) -> BaseItemDto {
        BaseItemDto(
            id: id,
            name: name ?? id,
            type: type,
            userData: UserItemDataDto(isFavorite: isFavourite, key: id)
        )
    }

    /// A client pointed at a closed local port. Building stream URLs succeeds,
    /// so queue state advances exactly as it does in the app, while any real
    /// request fails immediately without reaching the network.
    static func offlineClient() -> JellyfinService {
        JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            deviceInfo: deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        )
    }

    /// A client whose requests are served by ``URLProtocolStub``. Pass a
    /// distinctive `token` to assert it never reaches somewhere it must not —
    /// the manifest, say.
    static func stubbedClient(token: String = "token", policy: UserMediaPolicy? = nil) -> JellyfinService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return JellyfinService(
            baseURL: URL(string: "https://example.com/jellyfin")!,
            deviceInfo: deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: token, policy: policy),
            sessionConfiguration: configuration
        )
    }

    /// A repository backed by ``stubbedClient()``.
    static func stubbedRepository() -> LibraryRepository {
        LibraryRepository(client: stubbedClient())
    }

    /// A repository with no client, standing in for the signed-out state.
    static func signedOutRepository() -> LibraryRepository {
        LibraryRepository(client: nil)
    }

    /// A Jelly Jams Backend whose requests are served by ``URLProtocolStub``.
    static func stubbedBackend() -> JellyJamsBackend {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return JellyJamsBackend(
            baseURL: URL(string: "https://backend.example.com")!,
            deviceInfo: deviceInfo,
            sessionConfiguration: configuration
        )
    }

    static let deviceInfo = DeviceInfo(
        clientName: "JellyJamsTests",
        version: "1",
        deviceName: "Test Mac",
        deviceId: "device-id",
        deviceOS: "macOS"
    )

    /// A fixed handover key the suites install into ``HandoverKeys/configured``
    /// so sealing and opening run identically on every machine — a source
    /// build's Info.plist carries no release secret by default, while a
    /// developer build may carry a different one.
    static let handoverAuthKey = HandoverAuthKey(
        hex: "0f0e0d0c0b0a09080706050403020100000102030405060708090a0b0c0d0e0f",
        version: 1
    )!

    /// A discovered device as a browse hands one over. The endpoint is a
    /// closed local port, so a monitor's polls fail at once and harmlessly —
    /// the follow rules run their reconciliation without needing a LAN.
    /// The user fingerprint defaults to the suites' signed-in account, so
    /// the same-user handover is offered unless a test names another user.
    static func handoverDevice(
        id: String = "source-1",
        name: String = "Test iPhone",
        userFingerprint: String? = HandoverIdentity.userFingerprint(userId: "user-id"),
        sessionId: String? = nil,
        lastActive: Date = Date()
    ) -> HandoverDevice {
        HandoverDevice(
            id: id,
            name: name,
            deviceClass: "iphone",
            userFingerprint: userFingerprint,
            sessionId: sessionId,
            endpoint: .hostPort(host: "127.0.0.1", port: 9),
            lastActive: lastActive
        )
    }

    /// A handover snapshot as another device would publish it: one entry per
    /// id, entry identities stable unless the caller names them.
    static func handoverSnapshot(
        queueIDs: [String] = ["a", "b"],
        entryIDs: [UUID]? = nil,
        currentIndex: Int? = 0,
        currentTime: Double = 10,
        positionAsOf: Double = Date().timeIntervalSince1970,
        isPlaying: Bool = true,
        duration: Double = 200,
        infiniteQueueEnabled: Bool? = nil,
        listenId: UUID? = nil
    ) -> HandoverSnapshot {
        let ids = entryIDs ?? queueIDs.map { _ in UUID() }
        return HandoverSnapshot(
            deviceName: "Test iPhone",
            deviceClass: "iphone",
            seq: 1,
            queue: zip(ids, queueIDs).map { entryId, itemId in
                HandoverQueueEntry(
                    entryId: entryId,
                    itemId: itemId,
                    mediaSourceID: nil,
                    playlistItemID: nil,
                    runtimeSeconds: duration
                )
            },
            currentIndex: currentIndex,
            currentTime: currentTime,
            positionAsOf: positionAsOf,
            isPlaying: isPlaying,
            duration: duration,
            isShuffled: false,
            repeatMode: .repeatNone,
            infiniteQueueEnabled: infiniteQueueEnabled,
            playSessionId: "play-session",
            listenId: listenId,
            source: nil,
            currentTitle: queueIDs.first,
            currentArtist: "Test Artist"
        )
    }
}
