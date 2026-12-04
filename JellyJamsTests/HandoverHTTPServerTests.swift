import Network
import XCTest
@testable import JellyJams

/// The handover HTTP server exercised over real loopback TCP — the same
/// `NWListener`/`NWConnection` path the app uses, minus Bonjour.
final class HandoverHTTPServerTests: XCTestCase {
    private var server: HandoverHTTPServer?

    override func tearDown() async throws {
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    private func startServer(
        handler: @escaping @Sendable (HandoverHTTPServer.Request) async -> HandoverHTTPServer.Response
    ) async throws -> UInt16 {
        let server = HandoverHTTPServer(handler: handler)
        self.server = server
        return try await server.start()
    }

    func testGetRoutesWithLowercasedHeaders() async throws {
        let port = try await startServer { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.path, "/session")
            XCTAssertEqual(request.headers["authorization"], #"MediaBrowser Token="t""#)
            return .json(Data(#"{"ok":true}"#.utf8))
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/session")!)
        request.setValue(#"MediaBrowser Token="t""#, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, Data(#"{"ok":true}"#.utf8))
    }

    func testPostBodyIsReadInFull() async throws {
        let payload = Data(#"{"action":"pause"}"#.utf8)
        let port = try await startServer { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/control")
            XCTAssertEqual(request.body, payload)
            return HandoverHTTPServer.Response(status: 204, body: Data())
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/control")!)
        request.httpMethod = "POST"
        request.httpBody = payload
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
    }

    func testUnknownRouteIs404() async throws {
        let port = try await startServer { _ in .notFound }
        let (_, response) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)/nope")!
        )
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
    }

    func testMalformedRequestLineIs400() async throws {
        let port = try await startServer { _ in .json(Data()) }
        let answer = try await rawExchange("GARBAGE\r\n\r\n", port: port)
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 400"), answer)
    }

    func testOversizedHeaderBlockIs400() async throws {
        let port = try await startServer { _ in .json(Data()) }
        let padding = String(repeating: "x", count: 20 * 1024)
        let answer = try await rawExchange("GET /session HTTP/1.1\r\nX-Pad: \(padding)\r\n\r\n", port: port)
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 400"), answer)
    }

    func testClientAndServerMeetOverLoopback() async throws {
        let snapshot = TestFixtures.handoverSnapshot()
        let port = try await startServer { request in
            guard request.path == "/session" else { return .notFound }
            guard let data = try? JSONEncoder().encode(snapshot) else { return .serviceUnavailable }
            return .json(data)
        }
        let response = try await HandoverHTTPClient.get(
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            path: "/session",
            token: "t"
        )
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(HandoverSnapshot.self, from: response.body), snapshot)
    }

    func testClientTimesOutAgainstASilentPeer() async throws {
        // A listener that accepts but never answers.
        let listener = try NWListener(using: .tcp)
        let ready = XCTestExpectation(description: "listener ready")
        listener.stateUpdateHandler = { state in
            if state == .ready { ready.fulfill() }
        }
        listener.newConnectionHandler = { _ in }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        defer { listener.cancel() }
        let port = listener.port!.rawValue

        do {
            _ = try await HandoverHTTPClient.get(
                endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                path: "/session",
                token: "t",
                timeout: 0.3
            )
            XCTFail("Expected a timeout")
        } catch HandoverError.timedOut {
            // Expected.
        }
    }

    /// Sends raw bytes and reads the whole answer — for requests a proper
    /// HTTP client would never produce.
    private func rawExchange(_ text: String, port: UInt16) async throws -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "handover.tests.raw")
        final class State: @unchecked Sendable {
            var buffer = Data()
            var done = false
        }
        let state = State()
        return try await withCheckedThrowingContinuation { continuation in
            let resume: @Sendable (Result<String, Error>) -> Void = { result in
                queue.async {
                    guard !state.done else { return }
                    state.done = true
                    connection.cancel()
                    continuation.resume(with: result)
                }
            }
            queue.asyncAfter(deadline: .now() + 5) {
                resume(.failure(HandoverError.timedOut))
            }
            connection.stateUpdateHandler = { connectionState in
                switch connectionState {
                case .ready:
                    connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                        if let error { resume(.failure(error)) }
                    })
                case .failed(let error):
                    resume(.failure(error))
                default:
                    break
                }
            }
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    queue.async {
                        if let data { state.buffer.append(data) }
                        if isComplete || error != nil {
                            resume(.success(String(decoding: state.buffer, as: UTF8.self)))
                            return
                        }
                        receive()
                    }
                }
            }
            connection.start(queue: queue)
            receive()
        }
    }
}
