import Network
import XCTest
@testable import JellyJams

@MainActor
final class RemotePlaybackMonitorTests: XCTestCase {
    private var server: HandoverHTTPServer?

    override func setUp() {
        super.setUp()
        HandoverKeys.configured = TestFixtures.handoverAuthKey
    }

    override func tearDown() async throws {
        HandoverKeys.configured = nil
        server?.stop()
        server = nil
        URLProtocolStub.handler = nil
        try await super.tearDown()
    }

    // MARK: - Position extrapolation

    func testPausedPositionDoesNotMove() {
        let snapshot = TestFixtures.handoverSnapshot(currentTime: 42, isPlaying: false)
        let later = Date().addingTimeInterval(30)
        XCTAssertEqual(RemotePlaybackMonitor.extrapolatedTime(snapshot: snapshot, now: later), 42)
    }

    func testPlayingPositionAdvancesWithTheClock() {
        let asOf = Date().timeIntervalSince1970
        let snapshot = TestFixtures.handoverSnapshot(currentTime: 10, positionAsOf: asOf, isPlaying: true)
        let later = Date(timeIntervalSince1970: asOf + 3)
        XCTAssertEqual(RemotePlaybackMonitor.extrapolatedTime(snapshot: snapshot, now: later), 13, accuracy: 0.001)
    }

    func testExtrapolationClampsToDurationAndNeverRewinds() {
        let asOf = Date().timeIntervalSince1970
        let snapshot = TestFixtures.handoverSnapshot(
            currentTime: 195,
            positionAsOf: asOf,
            isPlaying: true,
            duration: 200
        )
        let later = Date(timeIntervalSince1970: asOf + 30)
        XCTAssertEqual(RemotePlaybackMonitor.extrapolatedTime(snapshot: snapshot, now: later), 200)
        let earlier = Date(timeIntervalSince1970: asOf - 5)
        XCTAssertEqual(RemotePlaybackMonitor.extrapolatedTime(snapshot: snapshot, now: earlier), 195)
    }

    // MARK: - Polling

    private func startSource(
        snapshot: HandoverSnapshot,
        status: Int = 200
    ) async throws -> HandoverDevice {
        let server = HandoverHTTPServer { request in
            guard request.path == "/session" else { return .notFound }
            guard status == 200, let data = try? JSONEncoder().encode(snapshot) else {
                return HandoverHTTPServer.Response(status: status, body: Data())
            }
            return .json(data)
        }
        self.server = server
        let port = try await server.start()
        return HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
    }

    func testPollResolvesTheQueueAndKeepsEntryIdentities() async throws {
        let entryIDs = [UUID(), UUID()]
        let snapshot = TestFixtures.handoverSnapshot(queueIDs: ["a", "b"], entryIDs: entryIDs)
        let device = try await startSource(snapshot: snapshot)
        URLProtocolStub.handler = { request in
            (try emptyResponse(for: request, statusCode: 200), itemsPayload([(id: "a", type: "Audio"), (id: "b", type: "Audio")]))
        }
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.stubbedClient(),
            token: "token",
            downloads: nil,
            pollInterval: .milliseconds(50)
        ) {}
        monitor.start()
        defer { monitor.stop() }

        let populated = await awaitEventually { monitor.queue.count == 2 }
        XCTAssertTrue(populated)
        XCTAssertEqual(monitor.queue.map(\.id), entryIDs)
        XCTAssertEqual(monitor.queue.compactMap(\.item.id), ["a", "b"])
        XCTAssertEqual(monitor.currentItem?.id, "a")
        XCTAssertTrue(monitor.isPlaying)
        XCTAssertTrue(monitor.isRemote)
        XCTAssertEqual(monitor.clock.duration, 200)
    }

    /// The source's Infinite Queue switch arrives with its snapshots — and
    /// an older source's answer, carrying no key, reads as no switch at all.
    func testPollPublishesTheSourcesInfiniteQueueSwitch() async throws {
        let device = try await startSource(
            snapshot: TestFixtures.handoverSnapshot(infiniteQueueEnabled: true)
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil,
            pollInterval: .milliseconds(50)
        ) {}
        monitor.start()
        defer { monitor.stop() }

        let published = await awaitEventually { monitor.infiniteQueueEnabled == true }
        XCTAssertTrue(published)
    }

    func testOlderSourceLeavesTheSwitchUndeclared() async throws {
        let device = try await startSource(snapshot: TestFixtures.handoverSnapshot())
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil,
            pollInterval: .milliseconds(50)
        ) {}
        monitor.start()
        defer { monitor.stop() }

        // Wait for a poll to have landed, then confirm the absent key reads
        // as "nothing to switch" rather than off.
        let playing = await awaitEventually { monitor.isPlaying }
        XCTAssertTrue(playing)
        XCTAssertNil(monitor.infiniteQueueEnabled)
    }

    func testTakeoverAnswersTheSnapshot() async throws {
        let snapshot = TestFixtures.handoverSnapshot(currentTime: 77, isPlaying: true)
        let server = HandoverHTTPServer { request in
            guard request.path == "/takeover", request.method == "POST" else { return .notFound }
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            return .json(data)
        }
        self.server = server
        let port = try await server.start()
        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil
        ) {}

        let answered = await monitor.takeOver()
        XCTAssertEqual(answered?.currentTime, 77)
        XCTAssertNil(monitor.errorMessage)
    }

    func testTakeoverFailureSurfacesAnError() async throws {
        let server = HandoverHTTPServer { _ in .unauthorized }
        self.server = server
        let port = try await server.start()
        let device = HandoverDevice(
            id: "source-1",
            name: "Test iPhone",
            deviceClass: "iphone",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            lastActive: Date()
        )
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil
        ) {}

        let answered = await monitor.takeOver()
        XCTAssertNil(answered)
        XCTAssertNotNil(monitor.errorMessage)
    }

    func testRepeatedFailuresReportTheSessionLost() async throws {
        let device = try await startSource(snapshot: TestFixtures.handoverSnapshot(), status: 500)
        let lost = XCTestExpectation(description: "session lost")
        let monitor = RemotePlaybackMonitor(
            device: device,
            client: TestFixtures.offlineClient(),
            token: "token",
            downloads: nil,
            pollInterval: .milliseconds(20)
        ) {
            lost.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }
        await fulfillment(of: [lost], timeout: 5)
    }
}
