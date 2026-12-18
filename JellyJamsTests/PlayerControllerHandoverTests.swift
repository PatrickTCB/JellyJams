import Network
import XCTest
@testable import JellyJams

@MainActor
final class PlayerControllerHandoverTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    override func tearDown() async throws {
        HandoverKeys.configured = nil
        URLProtocolStub.handler = nil
        try await super.tearDown()
    }

    func testSnapshotCarriesTheWholeListen() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        let snapshot = try XCTUnwrap(player.handoverSnapshot())
        XCTAssertEqual(snapshot.queue.compactMap(\.itemId), ["a", "b"])
        XCTAssertEqual(snapshot.queue.map(\.entryId), player.queue.map(\.id))
        XCTAssertEqual(snapshot.currentIndex, 0)
        XCTAssertTrue(snapshot.isPlaying)
        XCTAssertEqual(snapshot.v, HandoverIdentity.protocolVersion)
        XCTAssertEqual(snapshot.currentTitle, "a")
        XCTAssertFalse(snapshot.deviceClass.isEmpty)
        XCTAssertNil(snapshot.infiniteQueueEnabled, "No preferences wired: nothing to publish")
    }

    /// The switch the controller side lights by: the source publishes its
    /// own preference, and withholds it entirely while no backend is
    /// registered — a stale-looking switch is worse than none.
    func testSnapshotCarriesTheInfiniteQueueSwitch() throws {
        let suite = "PlayerControllerHandoverTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let registered = PreferencesStore(defaults: defaults)
        registered.recordRegistration(address: "https://backend.example.net", suffix: "_jams", playlist: "Server Mix")
        registered.infiniteQueueEnabled = true
        defer { withExtendedLifetime(registered) {} }

        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.configure(preferences: registered)
        player.play([TestFixtures.item(id: "a")])
        XCTAssertEqual(try XCTUnwrap(player.handoverSnapshot()).infiniteQueueEnabled, true)

        // The same choice with nothing registered behind it reads as no switch.
        let unregistered = PreferencesStore(defaults: UserDefaults(suiteName: suite + ".bare")!)
        unregistered.infiniteQueueEnabled = true
        defer {
            UserDefaults(suiteName: suite + ".bare")?.removePersistentDomain(forName: suite + ".bare")
            withExtendedLifetime(unregistered) {}
        }
        let bare = PlayerController()
        bare.configure(client: TestFixtures.offlineClient())
        bare.configure(preferences: unregistered)
        bare.play([TestFixtures.item(id: "a")])
        XCTAssertNil(try XCTUnwrap(bare.handoverSnapshot()).infiniteQueueEnabled)
    }

    func testSnapshotIsNilWithNothingLoaded() {
        XCTAssertNil(PlayerController().handoverSnapshot())
    }

    func testTakeoverSnapshotPausesAndKeepsTheQueue() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a"), TestFixtures.item(id: "b")])

        let snapshot = try XCTUnwrap(player.handoverTakeoverSnapshot())
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.queue.count, 2)
        XCTAssertEqual(snapshot.currentIndex, 0)
        // The source keeps its own listen — merely paused.
        XCTAssertEqual(player.currentItem?.id, "a")
    }

    func testAdoptingASnapshotReplacesTheQueueAndResumesThePosition() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "old")])

        let entryIDs = [UUID(), UUID()]
        let snapshot = TestFixtures.handoverSnapshot(
            queueIDs: ["a", "b"],
            entryIDs: entryIDs,
            currentIndex: 1,
            currentTime: 42,
            isPlaying: false
        )
        let adopted = await player.takeOver(snapshot)

        XCTAssertTrue(adopted)
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertEqual(player.queue.map(\.id), entryIDs)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.clock.currentTime, 42, accuracy: 0.5)
        XCTAssertFalse(player.isPlaying)
    }

    func testAdoptingAPlayingSnapshotPlays() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(queueIDs: ["a"], isPlaying: true))
        XCTAssertTrue(adopted)
        XCTAssertTrue(player.isPlaying)
    }

    /// A takeover that resolves none of the handed-over queue must leave this
    /// device's own listen alone. The source has already paused for the
    /// handover, so resuming whatever was loaded here plays the wrong music.
    func testATakeoverThatResolvesNothingLeavesTheLocalListenAlone() async throws {
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), emptyItemsPayload)
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.play([TestFixtures.item(id: "local")])
        player.pause()

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(queueIDs: ["a", "b"], isPlaying: true))

        XCTAssertFalse(adopted, "The caller must learn nothing landed: the source is still paused")
        XCTAssertFalse(player.isPlaying, "Nothing was adopted, so nothing may start playing")
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["local"], "A failed takeover replaces nothing")
    }

    /// The takeover must resume the *audio*, not just the scrubber. With a
    /// real playable file behind the track, the AVPlayer's own position after
    /// the takeover is the handover position. Asserting only `clock.currentTime`
    /// (as the adoption test above does) passes even when the seek never
    /// reaches the player — the scrubber right, the song audible from the top.
    func testTakeoverResumesTheAudioItselfNotJustTheScrubber() async throws {
        // A playable minute of silence, delivered as a download so the
        // takeover plays an actual file rather than a stubbed URL.
        let wav = Self.silentWAV(seconds: 60)
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), wav)
        }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "HandoverAudioTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let store = DownloadStore(directory: directory, session: URLSession(configuration: configuration))
        store.configure(client: TestFixtures.stubbedClient())
        store.download(BaseItemDto(container: "wav", id: "a", name: "a", type: .audio))
        let downloaded = await awaitEventually(timeout: 10) {
            store.isDownloaded(TestFixtures.item(id: "a"))
        }
        XCTAssertTrue(downloaded, "The playable file must land before the takeover")

        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio")]))
        }
        let player = PlayerController()
        player.configure(client: TestFixtures.stubbedClient())
        player.configure(downloads: store)
        defer { player.clearQueue() }

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(
            queueIDs: ["a"],
            currentIndex: 0,
            currentTime: 20,
            isPlaying: true,
            duration: 60
        ))
        XCTAssertTrue(adopted)

        // Let the item become ready and play a little; the precise snapshot
        // reads the AVPlayer itself, not the clock.
        try await Task.sleep(for: .seconds(2))
        // Evidence of live playback, so a failed load cannot pass via the
        // precise snapshot's clock fallback: the observer must have picked up
        // the file's real duration, and the playhead must have moved on.
        XCTAssertEqual(player.clock.duration, 60, accuracy: 1, "The item must actually load and play")
        let precise = try XCTUnwrap(player.handoverSnapshot(precise: true)).currentTime
        XCTAssertGreaterThan(precise, 20.5, "The audio itself must resume at the handover position, not from the top")
        XCTAssertEqual(precise, 21, accuracy: 1.5, "The audio itself must resume at the handover position, not from the top")
    }

    /// The same takeover against a *remote* stream: the WAV rides real HTTP
    /// with Range support, the shape of a Jellyfin static stream, so the
    /// `AVPlayerItem` is a remote asset — not ready at the moment the
    /// takeover seek fires, unlike a local file.
    func testTakeoverResumesTheAudioOfARemoteStream() async throws {
        let wav = Self.silentWAV(seconds: 60)
        let (listener, port) = try await startAudioServer(file: wav, delay: 0.5)
        defer { listener.cancel() }

        let client = JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        )
        let player = PlayerController()
        player.configure(client: client)
        defer { player.clearQueue() }

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(
            queueIDs: ["a"],
            currentIndex: 0,
            currentTime: 20,
            isPlaying: true,
            duration: 60
        ))
        XCTAssertTrue(adopted)

        // Wait for the audio itself to advance past the handover position;
        // the precise snapshot reads the AVPlayer itself, not the clock.
        // Startup latency — the queue lookup and the buffering over the
        // server's deliberate response delay — is not the property under
        // test (see the FLAC test for the full story). A failed load cannot
        // pass: the clock fallback never advances on its own.
        let resumed = await awaitEventually(timeout: 10) {
            (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 20.1
        }
        XCTAssertTrue(resumed, "The audio itself must resume at the handover position, not from the top")
        XCTAssertEqual(player.clock.duration, 60, accuracy: 1, "The item must actually load and play")
        let resumedAt = try XCTUnwrap(player.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(resumedAt, 20, accuracy: 1.5, "The audio itself must resume at the handover position, not beyond it")
        // Once playing, the audio must keep real time from where it resumed.
        let mark = Date()
        try await Task.sleep(for: .seconds(2))
        let precise = try XCTUnwrap(player.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(precise, resumedAt + Date().timeIntervalSince(mark), accuracy: 0.5,
                       "The audio must continue at real-time rate from the handover position")
        XCTAssertEqual(player.clock.currentTime, precise, accuracy: 1, "The scrubber must agree with the audio")
    }

    /// A shutdown during a listen can move an already streaming song onto a
    /// file downloaded since it began, without restarting it or losing the queue.
    func testServerShutdownMovesTheStreamToANewlyDownloadedCopy() async throws {
        let wav = Self.silentWAV(seconds: 60)
        let (listener, port) = try await startAudioServer(file: wav)
        defer { listener.cancel() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = DownloadStore(directory: directory, session: .shared)
        let player = PlayerController()
        player.configure(downloads: downloads)
        player.configure(client: JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!, deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        ))
        defer { player.clearQueue() }
        let song = TestFixtures.item(id: "a")
        player.play([song, TestFixtures.item(id: "b")])
        player.seek(to: 15)
        let streaming = await awaitEventually { (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 15.1 }
        XCTAssertTrue(streaming)
        // Different duration so an already buffered stream cannot pass for
        // playback of the local file.
        try Self.silentWAV(seconds: 45).write(to: directory.appending(path: "a.wav"))
        downloads.entries["a"] = .init(track: song, filename: "a.wav", order: 1, sources: ["a"])
        player.setServerUnavailable(true)
        let continued = await awaitEventually {
            player.clock.duration == 45 && (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 15.6
        }
        XCTAssertTrue(continued)
        XCTAssertEqual(player.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertTrue(player.isPlaying)
        XCTAssertNil(player.errorMessage)
    }

    func testSelectingAStreamDuringAnAnnouncedRestartDoesNotPresentAPlaybackProblem() {
        let player = PlayerController()
        defer { player.clearQueue() }
        player.configure(client: TestFixtures.offlineClient())
        player.setServerUnavailable(true)
        player.play([TestFixtures.item(id: "song")])
        XCTAssertEqual(player.currentItem?.id, "song")
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.errorMessage)
    }

    func testServerRestartParksAStreamUntilTheListenerResumes() async throws {
        let (listener, port) = try await startAudioServer(file: Self.silentWAV(seconds: 60))
        defer { listener.cancel() }
        let player = PlayerController()
        defer { player.clearQueue() }
        player.configure(client: JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!, deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        ))
        player.play([TestFixtures.item(id: "a")])
        player.seek(to: 12)
        let playing = await awaitEventually { (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 12.1 }
        XCTAssertTrue(playing)
        player.setServerUnavailable(true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentItem?.id, "a")
        XCTAssertGreaterThan(player.clock.currentTime, 12)
        player.setServerUnavailable(false)
        XCTAssertFalse(player.isPlaying, "Reconnecting isn't a Play command")
        player.resume()
        let resumed = await awaitEventually { (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 12.6 }
        XCTAssertTrue(resumed)
        XCTAssertNil(player.errorMessage)
    }

    /// The whole handover flow, not just the player's adoption: a source
    /// playing a real file and advertising its session, a destination
    /// monitoring it, and "Move playback session here" over real HTTP —
    /// then the jump back. After each jump the destination's *audio* must
    /// continue from the source's exact handover position, and its scrubber
    /// must agree with the audio. This is the user's report: jumps leaving
    /// the audio ~20s behind the scrubber.
    func testMovePlaybackHereAndBackKeepsAudioAndScrubberTogether() async throws {
        let wav = Self.silentWAV(seconds: 120)
        let (listener, port) = try await startAudioServer(file: wav, delay: 0.2)
        defer { listener.cancel() }
        let client = JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        )
        let user = SessionStore.StoredUser(
            id: "user-id",
            name: "Tester",
            serverURL: URL(string: "http://127.0.0.1:\(port)")!,
            serverName: nil,
            serverId: "server-id"
        )

        // Source: playing the track, advertising its session.
        let source = PlayerController()
        source.configure(client: client)
        let sourceHandover = HandoverService(router: PlaybackRouter(player: source))
        sourceHandover.configure(player: source, downloads: DownloadStore(), preferences: PreferencesStore())
        sourceHandover.configure(client: client, user: user, deviceInfo: TestFixtures.deviceInfo)
        // Let the service's observation tasks register before the state they
        // follow changes — in the app they wire at launch, long before play.
        try await Task.sleep(for: .milliseconds(100))
        source.play([TestFixtures.item(id: "a")])
        let sourceUp = await awaitEventually { sourceHandover.server?.port != nil }
        XCTAssertTrue(sourceUp)
        try await Task.sleep(for: .seconds(3))

        // Destination: idle, monitoring the source over loopback.
        let destination = PlayerController()
        destination.configure(client: client)
        let destinationHandover = HandoverService(router: PlaybackRouter(player: destination))
        destinationHandover.configure(player: destination, downloads: DownloadStore(), preferences: PreferencesStore())
        destinationHandover.configure(client: client, user: user, deviceInfo: TestFixtures.deviceInfo)
        try await Task.sleep(for: .milliseconds(100))
        let sourceDevice = HandoverDevice(
            id: "source-instance",
            name: "Source",
            deviceClass: "macbook",
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(sourceHandover.server?.port))!),
            lastActive: Date()
        )
        // The browse's answer, driven directly: a selected device must be a
        // discovered one, or the reconciler ends the monitor as "gone away".
        destinationHandover.publish(discovered: [sourceDevice])
        destinationHandover.select(sourceDevice)
        let monitoring = await awaitEventually { destinationHandover.monitor?.currentItem != nil }
        XCTAssertTrue(monitoring, "The monitor must resolve the source's queue")

        // Jump 1: source → destination.
        let before1 = try XCTUnwrap(source.handoverSnapshot(precise: true)).currentTime
        destinationHandover.movePlaybackHere()
        let landed1 = await awaitEventually(timeout: 10) {
            destination.isPlaying && destinationHandover.monitor == nil
        }
        XCTAssertTrue(landed1, "The takeover must land and play")
        // Wait for the destination's audio to advance past the handover
        // point. How long the jump takes — the HTTP round trip, the queue
        // resolution, the buffering — is not position drift; budgeting it
        // into a wall-clock tolerance flaked whenever startup ran long.
        let resumed1 = await awaitEventually(timeout: 10) {
            (destination.handoverSnapshot(precise: true)?.currentTime ?? 0) > before1 + 0.1
        }
        XCTAssertTrue(resumed1, "Jump 1: the audio must continue from the handover point, not from the top")
        let resumedAt1 = try XCTUnwrap(destination.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(resumedAt1, before1, accuracy: 1.5,
                       "Jump 1: the audio must resume at the handover point, not beyond it")
        let mark1 = Date()
        try await Task.sleep(for: .seconds(2))
        let precise1 = try XCTUnwrap(destination.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(precise1, resumedAt1 + Date().timeIntervalSince(mark1), accuracy: 0.5,
                       "Jump 1: the audio must keep real time from the handover point")
        XCTAssertEqual(destination.clock.currentTime, precise1, accuracy: 1,
                       "Jump 1: the scrubber must agree with the audio")
        XCTAssertFalse(source.isPlaying, "The source must pause on handover")

        // Jump 2: destination → source, the same flow in reverse.
        let destinationUp = await awaitEventually { destinationHandover.server?.port != nil }
        XCTAssertTrue(destinationUp)
        let destinationDevice = HandoverDevice(
            id: "destination-instance",
            name: "Destination",
            deviceClass: "iphone",
            userFingerprint: HandoverIdentity.userFingerprint(userId: user.id),
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(destinationHandover.server?.port))!),
            lastActive: Date()
        )
        sourceHandover.publish(discovered: [destinationDevice])
        sourceHandover.select(destinationDevice)
        let monitoringBack = await awaitEventually(timeout: 12) { sourceHandover.monitor?.currentItem != nil }
        XCTAssertTrue(monitoringBack)
        let before2 = try XCTUnwrap(destination.handoverSnapshot(precise: true)).currentTime
        sourceHandover.movePlaybackHere()
        let landed2 = await awaitEventually(timeout: 10) {
            source.isPlaying && sourceHandover.monitor == nil
        }
        XCTAssertTrue(landed2, "The jump back must land and play")
        let resumed2 = await awaitEventually(timeout: 10) {
            (source.handoverSnapshot(precise: true)?.currentTime ?? 0) > before2 + 0.1
        }
        XCTAssertTrue(resumed2, "Jump 2: the audio must continue from the handover point, not from the top")
        let resumedAt2 = try XCTUnwrap(source.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(resumedAt2, before2, accuracy: 1.5,
                       "Jump 2: the audio must resume at the handover point, not beyond it")
        let mark2 = Date()
        try await Task.sleep(for: .seconds(2))
        let precise2 = try XCTUnwrap(source.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(precise2, resumedAt2 + Date().timeIntervalSince(mark2), accuracy: 0.5,
                       "Jump 2: the audio must keep real time from the handover point")
        XCTAssertEqual(source.clock.currentTime, precise2, accuracy: 1,
                       "Jump 2: the scrubber must agree with the audio")
        XCTAssertFalse(destination.isPlaying, "The destination must pause on handing back")

        sourceHandover.isForeground = false
        destinationHandover.isForeground = false
        source.clearQueue()
        destination.clearQueue()
        sourceHandover.endMonitoring()
        destinationHandover.endMonitoring()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// The takeover against a real FLAC stream — the format the handover
    /// offset was reported on. FLAC carries no seek table, so a remote seek
    /// relies on byte-offset estimation; this locks down that the audio
    /// resumes at the handover position and the scrubber agrees with it.
    func testTakeoverResumesTheAudioOfAFLACStream() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "handover-noise-60s", withExtension: "flac"))
        let flac = try Data(contentsOf: url)
        let (listener, port) = try await startAudioServer(file: flac, delay: 0.5, contentType: "audio/flac")
        defer { listener.cancel() }
        let client = JellyfinService(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            deviceInfo: TestFixtures.deviceInfo,
            credentials: ServerCredentials(userId: "user-id", token: "token")
        )
        let player = PlayerController()
        player.configure(client: client)
        defer { player.clearQueue() }

        let adopted = await player.takeOver(TestFixtures.handoverSnapshot(
            queueIDs: ["a"], currentIndex: 0, currentTime: 30, isPlaying: true, duration: 60
        ))
        XCTAssertTrue(adopted)
        // Wait for the audio itself to advance past the handover position.
        // How long startup takes is not the property under test: the queue
        // lookup, the format sniff and — with no seek table — the seek's
        // byte-range estimation each ride the server's deliberate response
        // delay, and AVPlayer's extra range round-trips vary run to run.
        // Budgeting all of that into a wall-clock tolerance flaked whenever
        // startup ran long, even though the audio resumed at exactly the
        // handover point.
        let resumed = await awaitEventually(timeout: 10) {
            (player.handoverSnapshot(precise: true)?.currentTime ?? 0) > 30.1
        }
        XCTAssertTrue(resumed, "The audio must resume at the handover position, not from the top")
        XCTAssertEqual(player.clock.duration, 60, accuracy: 1, "The FLAC item must actually load and play")
        let resumedAt = try XCTUnwrap(player.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(resumedAt, 30, accuracy: 1.5, "The audio must resume at the handover position, not beyond it")
        // Once playing, the audio must keep real time from where it resumed —
        // a seek that never reached the player drifts further behind every second.
        let mark = Date()
        try await Task.sleep(for: .seconds(2))
        let precise = try XCTUnwrap(player.handoverSnapshot(precise: true)).currentTime
        XCTAssertEqual(precise, resumedAt + Date().timeIntervalSince(mark), accuracy: 0.5,
                       "The audio must continue at real-time rate from the handover position")
        XCTAssertEqual(player.clock.currentTime, precise, accuracy: 1, "The scrubber must agree with the audio")
    }

    /// One loopback HTTP server for the remote-stream takeover: `/Audio/…`
    /// serves `file` with Range support (206), `/Items` answers the
    /// items payload, `/Users/Me` answers the signed-in user id, and
    /// everything else (playback reporting) answers `{}`.
    private func startAudioServer(file: Data, delay: TimeInterval = 0, contentType: String = "audio/wav") async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp)
        let ready = XCTestExpectation(description: "audio server ready")
        listener.stateUpdateHandler = { state in
            if state == .ready { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            let queue = DispatchQueue(label: "handover.tests.audio.conn")
            final class Buffer: @unchecked Sendable { var data = Data() }
            let buffer = Buffer()
            connection.start(queue: queue)
            @Sendable func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    queue.async {
                        if let data { buffer.data.append(data) }
                        let text = String(decoding: buffer.data, as: UTF8.self)
                        if text.contains("\r\n\r\n") {
                            let response = Self.httpResponse(for: text, file: file, contentType: contentType)
                            queue.asyncAfter(deadline: .now() + delay) {
                                connection.send(content: response, completion: .contentProcessed { _ in
                                    connection.cancel()
                                })
                            }
                        } else if isComplete || error != nil {
                            connection.cancel()
                        } else {
                            receive()
                        }
                    }
                }
            }
            receive()
        }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        return (listener, listener.port!.rawValue)
    }

    nonisolated private static func httpResponse(for request: String, file: Data, contentType: String = "audio/wav") -> Data {
        let lines = request.components(separatedBy: "\r\n")
        let path = (lines.first ?? "").split(separator: " ").dropFirst().first.map(String.init) ?? ""
        guard path.hasPrefix("/Audio") else {
            let body: String
            if path.contains("/Items") {
                body = String(decoding: itemsPayload([(id: "a", type: "Audio")]), as: UTF8.self)
            } else if path.contains("/Users/Me") {
                // The handover API verifies the presented token against the
                // signed-in server; the loopback server answers as the account.
                body = #"{"Id":"user-id"}"#
            } else {
                body = "{}"
            }
            return Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        }
        var start = 0
        var end = file.count - 1
        var status = "200 OK"
        var contentRange = ""
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = rangeLine.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces),
           spec.hasPrefix("bytes=") {
            let parts = spec.dropFirst(6).split(separator: "-", maxSplits: 1)
            if let first = parts.first, let requested = Int(first) { start = requested }
            if parts.count > 1, let requested = Int(parts[1]) { end = requested }
            start = max(0, min(start, file.count - 1))
            end = max(start, min(end, file.count - 1))
            status = "206 Partial Content"
            contentRange = "Content-Range: bytes \(start)-\(end)/\(file.count)\r\n"
        }
        let chunk = file[start ... end]
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nAccept-Ranges: bytes\r\n\(contentRange)Content-Length: \(chunk.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + chunk
    }

    /// A RIFF/WAVE file of digital silence: 16-bit mono PCM, enough real
    /// audio for an `AVPlayer` to load, seek and play.
    private static func silentWAV(seconds: Int) -> Data {
        let sampleRate = 8000
        let dataSize = sampleRate * seconds * 2
        var data = Data()
        func append(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func appendLE32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendLE16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF"); appendLE32(UInt32(36 + dataSize)); append("WAVE")
        append("fmt "); appendLE32(16); appendLE16(1); appendLE16(1)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 2)); appendLE16(2); appendLE16(16)
        append("data"); appendLE32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        return data
    }

    func testAbandoningForMonitoringClearsEverything() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])
        #if os(iOS)
        let key = "jellyjams.playbackState"
        UserDefaults.standard.set(Data("stale".utf8), forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        #endif

        player.abandonForMonitoring()

        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentItem)
        XCTAssertFalse(player.isPlaying)
        #if os(iOS)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
        #endif
    }

    // MARK: - Router

    func testRouterServesTheMonitorWhileThereIsOne() async throws {
        let player = PlayerController()
        let router = PlaybackRouter(player: player)
        XCTAssertFalse(router.surface.isRemote)

        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: 9),
            lastActive: Date()
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil
        ) {}
        router.monitor = monitor
        XCTAssertTrue(router.surface.isRemote)

        router.monitor = nil
        XCTAssertFalse(router.surface.isRemote)
    }

    // MARK: - Service

    private func makeHandover(player: PlayerController, router: PlaybackRouter) -> HandoverService {
        let handover = HandoverService(router: router)
        handover.configure(player: player, downloads: DownloadStore(), preferences: PreferencesStore())
        handover.configure(
            client: TestFixtures.offlineClient(),
            user: SessionStore.StoredUser(
                id: "user-id",
                name: "Tester",
                serverURL: URL(string: "http://127.0.0.1:9")!,
                serverName: nil,
                serverId: "server-id"
            ),
            deviceInfo: TestFixtures.deviceInfo
        )
        return handover
    }

    func testSelectingADeviceDitchesTheLocalListen() async throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        player.play([TestFixtures.item(id: "a")])

        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()
        handover.select(device)

        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNotNil(handover.monitor)
        XCTAssertTrue(router.surface.isRemote)

        handover.endMonitoring()
        XCTAssertNil(router.monitor)
        XCTAssertFalse(router.surface.isRemote)
    }

    /// An idle device stays its own: discovering sessions — however recently
    /// active — never starts controlling one. Monitoring begins only from an
    /// explicit pick in the handover menu.
    func testIdleDeviceDoesNotFollowDiscoveredSessions() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)

        handover.publish(discovered: [
            TestFixtures.handoverDevice(id: "newer"),
            TestFixtures.handoverDevice(id: "older", lastActive: Date().addingTimeInterval(-60))
        ])

        XCTAssertNil(handover.monitor)
        XCTAssertFalse(router.surface.isRemote)
        XCTAssertEqual(handover.discoveredDevices.map(\.id), ["newer", "older"],
                       "The menu still lists what the browse found, newest first")
    }

    /// The menu's entry for this device: the followed session is let go and
    /// this device sits at its own empty player — and the browse listing the
    /// session again does not snap it back up.
    func testReturningToLocalEndsMonitoring() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()

        handover.publish(discovered: [device])
        handover.select(device)
        XCTAssertNotNil(handover.monitor)

        handover.returnToLocal()

        XCTAssertNil(handover.monitor)
        XCTAssertFalse(router.surface.isRemote)

        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor, "Only a menu pick starts monitoring, never the browse")
    }

    /// A local listen (Siri) still ends an explicitly picked
    /// monitoring session — and when the listen ends, nothing resumes:
    /// the device is idle and its own again.
    func testALocalListenEndsMonitoringAndNothingResumesIt() throws {
        let player = PlayerController()
        player.configure(client: TestFixtures.offlineClient())
        let router = PlaybackRouter(player: player)
        let handover = makeHandover(player: player, router: router)
        let device = TestFixtures.handoverDevice()

        handover.publish(discovered: [device])
        handover.select(device)
        XCTAssertNotNil(handover.monitor)

        player.play([TestFixtures.item(id: "a")])
        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor, "Local playback takes precedence over following")

        // The listen ended — idle again, and still nobody's controller.
        player.clearQueue()
        handover.publish(discovered: [device])
        XCTAssertNil(handover.monitor)
        XCTAssertFalse(router.surface.isRemote)
    }
}
