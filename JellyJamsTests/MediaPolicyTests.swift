import AVFoundation
import XCTest
@testable import JellyJams

@MainActor
final class MediaPolicyTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    private func makePlayer() -> PlayerController {
        let suite = "MediaPolicyTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return PlayerController(defaults: UserDefaults(suiteName: suite)!)
    }

    func testBrowseOnlyUserCanReadTheLibraryButCannotStartOrAdoptAQueue() async throws {
        let requests = RequestRecorder()
        URLProtocolStub.handler = { request in
            requests.record(request)
            return (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "song", type: "Audio")]))
        }
        let client = TestFixtures.stubbedClient(policy: .init(enableMediaPlayback: false))
        let tracks = try await client.tracks(byIds: ["song"])
        XCTAssertEqual(tracks.compactMap(\.id), ["song"])
        let player = makePlayer()
        player.configure(client: client)
        player.play(tracks)
        player.playNext(tracks)
        player.addToQueue(tracks)
        player.resume()
        let landed = await player.takeOver(TestFixtures.handoverSnapshot(queueIDs: ["song"]))

        XCTAssertFalse(landed)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentItem)
        XCTAssertFalse(player.isPlaying)
        XCTAssertThrowsError(try client.streamURL(itemId: "song", mediaSourceId: nil))
        XCTAssertEqual(requests.all.map(\.path), ["/jellyfin/Items"])
    }

    /// Jellyfin grants the server permission to transcode audio on request,
    /// so an explicit `false` is the native-only setting. A missing field
    /// (accounts saved before policy was recorded) changes nothing.
    func testTranscodingPermissionIsNativeOnlyWhenFalse() {
        XCTAssertTrue(UserMediaPolicy(enableAudioPlaybackTranscoding: false).requiresNativePlayback)
        XCTAssertFalse(UserMediaPolicy(enableAudioPlaybackTranscoding: true).requiresNativePlayback)
        XCTAssertFalse(UserMediaPolicy().requiresNativePlayback)
    }

    func testTranscodingAllowedRequestCarriesTheBitrateHint() throws {
        let client = TestFixtures.stubbedClient(policy: .init(
            enableAudioPlaybackTranscoding: true, remoteClientBitrateLimit: 192_000
        ))
        let stream = try client.streamURL(itemId: "song", mediaSourceId: "source", bitrateLimit: 192_000)
        let request = RecordedRequest(URLRequest(url: stream))
        XCTAssertEqual(request.value(for: "static"), "true")
        XCTAssertEqual(request.value(for: "audioBitRate"), "192000",
                       "A user allowed to transcode gets the bitrate cap as an encoding hint")
    }

    func testRemoteLimitSelectsALowerBitrateOriginalWithoutTranscoding() throws {
        let client = TestFixtures.stubbedClient(policy: .init(
            enableAudioPlaybackTranscoding: false, remoteClientBitrateLimit: 192_000
        ))
        let item = BaseItemDto(id: "song", mediaSources: [
            .init(bitrate: 1_200_000, id: "lossless"),
            .init(bitrate: 192_000, id: "smaller"),
        ], type: .audio)
        let limit = client.streamingBitrateLimit
        let stream = try client.streamURL(
            itemId: item.id, mediaSourceId: item.mediaSourceID(withinBitrateLimit: limit), bitrateLimit: limit
        )
        let request = RecordedRequest(URLRequest(url: stream))
        XCTAssertEqual(request.value(for: "static"), "true")
        XCTAssertEqual(request.value(for: "mediaSourceId"), "smaller")
        XCTAssertNil(request.value(for: "audioCodec"))
        XCTAssertNil(request.value(for: "audioBitRate"), "A native-only request has no encoding options")
        XCTAssertEqual(try item.mediaSourceID(withinBitrateLimit: nil), "lossless")
        XCTAssertNil(TestFixtures.stubbedClient(policy: .init(remoteClientBitrateLimit: 0)).streamingBitrateLimit)
    }

    func testOverLimitOriginalNeverStartsWhenOnlyNativePlaybackIsAllowed() {
        let client = TestFixtures.stubbedClient(policy: .init(
            enableAudioPlaybackTranscoding: false, remoteClientBitrateLimit: 128_000
        ))
        let player = makePlayer()
        defer { player.clearQueue() }
        player.configure(client: client)
        player.play([BaseItemDto(id: "song", mediaSources: [.init(bitrate: 320_000)], type: .audio)])
        player.resume()

        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.canRetryPlayback)
        XCTAssertEqual(player.errorMessage,
                       "This song cannot be played natively and cannot be transcoded due to a policy set by your Jellyfin server admin")
    }

    func testOnlyNativeFormatFailuresAreAttributedToTranscodingPolicy() {
        let format = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.decoderNotFound.rawValue)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: format])
        XCTAssertTrue(PlayerController.isFormatFailure(wrapped))
        XCTAssertFalse(PlayerController.isFormatFailure(URLError(.notConnectedToInternet)))
    }

    /// A local file is exempt from the network cap. AVPlayer actually opens it,
    /// and its decoder's rejection, rather than a bitrate check, raises the alert.
    func testNativeDecoderRejectionOnADownloadShowsThePolicyAlert() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = DownloadStore(directory: directory, session: .shared)
        let song = BaseItemDto(id: "song", mediaSources: [.init(bitrate: 320_000)], type: .audio)
        try Data("unsupported audio format".utf8).write(to: directory.appending(path: "song.mp3"))
        downloads.entries["song"] = .init(track: song, filename: "song.mp3", order: 1, sources: ["song"])
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 204), Data())
        }
        let player = makePlayer()
        defer { player.clearQueue() }
        player.configure(downloads: downloads)
        player.configure(client: TestFixtures.stubbedClient(policy: .init(
            enableAudioPlaybackTranscoding: false, remoteClientBitrateLimit: 128_000
        )))
        player.play([song])

        XCTAssertNil(player.errorMessage, "The remote limit doesn't apply to a file on disk")
        let failed = await awaitEventually { player.errorMessage != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(player.errorMessage, JellyfinError.transcodingDisabled.errorDescription)
        XCTAssertFalse(player.canRetryPlayback)
    }
}
