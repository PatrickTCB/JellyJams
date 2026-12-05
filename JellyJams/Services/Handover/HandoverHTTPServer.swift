import Foundation
import Network
import OSLog

let handoverLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "net.aseriesoftubes.JellyJams",
    category: "Handover"
)

enum HandoverError: LocalizedError, Sendable, Equatable {
    case connectionFailed
    case timedOut
    case malformedResponse
    case httpStatus(Int)
    /// The peer could not read this build's credential (or this build could
    /// not read its answer) because the handover keys skew — two devices,
    /// two different builds of the app.
    case versionMismatch
    /// This build carries no handover key: it cannot seal what it is asked
    /// to send. Reached only on a source build made without the release
    /// secret, where the feature was never meant to be talking at all.
    case credentialUnavailable

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return "The other device could not be reached."
        case .timedOut:
            return "The other device did not answer in time."
        case .malformedResponse:
            return "The other device sent an unreadable answer."
        case .httpStatus(let status):
            return "The other device refused the request (\(status))."
        case .versionMismatch:
            return "The other device is running a different build of Jelly Jams. Update both."
        case .credentialUnavailable:
            return "This build of Jelly Jams has no handover key configured."
        }
    }

    /// The error a refused request answers with: an auth complaint travels
    /// in the `X-Handover-Error` header and reads as a version mismatch;
    /// anything else keeps its status.
    static func refused(_ response: HandoverHTTPClient.Response) -> HandoverError {
        switch response.headers["x-handover-error"] {
        case "key-version", "undecipherable":
            return .versionMismatch
        default:
            return .httpStatus(response.status)
        }
    }
}

/// A one-shot resume: the first call wins, later ones are ignored. A class
/// so the `@Sendable` closures Network hands back can share it; every call
/// arrives on one dispatch queue, which is what makes the unchecked
/// Sendable sound — the same confinement the server itself uses.
private final class OneShot<T>: @unchecked Sendable {
    private var done = false
    private let body: (Result<T, Error>) -> Void

    init(_ body: @escaping (Result<T, Error>) -> Void) {
        self.body = body
    }

    func resume(_ result: Result<T, Error>) {
        guard !done else { return }
        done = true
        body(result)
    }
}

/// A minimal HTTP/1.1 server for the handover API, built on `NWListener`.
/// One request per connection (`Connection: close`), JSON in and out —
/// enough for `GET /session`, `POST /control` and `POST /takeover`, and
/// debuggable with curl. When started with a service name it also registers
/// the Bonjour advertisement; ``updateService(name:txtRecord:)`` refreshes
/// the TXT records without dropping the listener.
///
/// All mutable state lives on ``queue``; the request handler is async and
/// free to hop to whatever actor it needs (the app routes it to the main
/// actor, where the player lives).
final class HandoverHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        /// Header names lowercased.
        let headers: [String: String]
        let body: Data
    }

    struct Response: Sendable {
        let status: Int
        let body: Data
        /// Extra response headers, name as written (the client matches them
        /// case-insensitively).
        var headers: [String: String] = [:]

        static func json(_ data: Data, status: Int = 200) -> Response {
            Response(status: status, body: data)
        }

        static let badRequest = Response(status: 400, body: Data())
        static let unauthorized = Response(status: 401, body: Data())
        /// A refusal that names its reason, so the asking device can tell a
        /// credential it could not read from a token the server rejected.
        static func unauthorized(reason: HandoverCredentialFailure) -> Response {
            Response(status: 401, body: Data(), headers: ["X-Handover-Error": reason.wireReason])
        }
        static let notFound = Response(status: 404, body: Data())
        static let serviceUnavailable = Response(status: 503, body: Data())
    }

    /// Bounds so a malformed or hostile request cannot grow memory without
    /// limit: headers up to 16 KB, bodies up to 256 KB.
    private static let maxHeaderBytes = 16 * 1024
    private static let maxBodyBytes = 256 * 1024
    /// A connection that never completes its request is dropped after this.
    private static let connectionTimeout: TimeInterval = 10

    private let queue = DispatchQueue(label: "net.aseriesoftubes.JellyJams.handover.http")
    private let handler: @Sendable (Request) async -> Response
    private var listener: NWListener?
    private var liveConnections: [NWConnection] = []

    /// Whether the listener is up — starting or ready. False once it has
    /// failed or been stopped: the wrapper survives, but nothing answers,
    /// and the owner must start a fresh one rather than refresh this one's
    /// advertisement.
    var isAlive: Bool { queue.sync { listener != nil } }

    /// The port the listener answers on once ready; nil while starting or dead.
    var port: UInt16? { queue.sync { listener?.port?.rawValue } }

    /// Called when the listener fails on its own — the network went away,
    /// the system reclaimed it — after it has stopped itself. The owner
    /// decides whether to start a fresh one; a deliberate ``stop()`` never
    /// calls this.
    var onFailure: (@Sendable () -> Void)?

    init(handler: @escaping @Sendable (Request) async -> Response) {
        self.handler = handler
    }

    deinit {
        listener?.cancel()
    }

    /// Starts listening on an ephemeral port and answers with it. A
    /// `serviceName` registers the Bonjour advertisement alongside; nil
    /// listens without one (loopback tests).
    func start(serviceName: String? = nil, txtRecord: NWTXTRecord? = nil) async throws -> UInt16 {
        let listener = try NWListener(using: .tcp)
        if let serviceName {
            listener.service = NWListener.Service(
                name: serviceName,
                type: HandoverIdentity.serviceType,
                domain: "local",
                txtRecord: txtRecord?.data
            )
        }
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let resume = OneShot<UInt16> { continuation.resume(with: $0) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    resume.resume(.success(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    handoverLogger.error("Handover listener failed: \(error.localizedDescription, privacy: .public)")
                    self?.stop()
                    self?.onFailure?()
                    resume.resume(.failure(error))
                case .cancelled:
                    resume.resume(.failure(HandoverError.connectionFailed))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    /// Refreshes the Bonjour advertisement's name and TXT records. Setting
    /// `service` re-registers without disturbing the listener or any open
    /// connection.
    func updateService(name: String, txtRecord: NWTXTRecord) {
        queue.async { [weak self] in
            self?.listener?.service = NWListener.Service(
                name: name,
                type: HandoverIdentity.serviceType,
                domain: "local",
                txtRecord: txtRecord.data
            )
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for connection in self.liveConnections { connection.cancel() }
            self.liveConnections = []
        }
    }

    // MARK: - Connections

    /// One connection's receive state, confined to ``queue``.
    private final class ConnectionState: @unchecked Sendable {
        var buffer = Data()
        var responded = false
    }

    private func accept(_ connection: NWConnection) {
        queue.async { [weak self] in
            guard let self else { connection.cancel(); return }
            self.liveConnections.append(connection)
            let state = ConnectionState()

            let finish: @Sendable () -> Void = { [weak self] in
                connection.cancel()
                guard let self else { return }
                self.queue.async {
                    self.liveConnections.removeAll { $0 === connection }
                }
            }

            // A request that never arrives in full must not hold the
            // connection open forever.
            self.queue.asyncAfter(deadline: .now() + Self.connectionTimeout) {
                if !state.responded {
                    state.responded = true
                    finish()
                }
            }

            @Sendable func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    self.queue.async {
                        guard !state.responded else { return }
                        if let data, !data.isEmpty {
                            state.buffer.append(data)
                            if state.buffer.count > Self.maxHeaderBytes + Self.maxBodyBytes {
                                state.responded = true
                                Self.send(.badRequest, on: connection, completion: finish)
                                return
                            }
                            if let request = Self.parse(state.buffer) {
                                state.responded = true
                                let handler = self.handler
                                Task {
                                    let response = await handler(request)
                                    self.queue.async {
                                        Self.send(response, on: connection, completion: finish)
                                    }
                                }
                                return
                            }
                            if Self.headersMalformed(state.buffer) {
                                state.responded = true
                                Self.send(.badRequest, on: connection, completion: finish)
                                return
                            }
                        }
                        if isComplete || error != nil {
                            // The peer closed before a full request arrived.
                            state.responded = true
                            finish()
                            return
                        }
                        receive()
                    }
                }
            }
            connection.start(queue: self.queue)
            receive()
        }
    }

    private static func send(
        _ response: Response,
        on connection: NWConnection,
        completion: @escaping @Sendable () -> Void
    ) {
        let reason: String
        switch response.status {
        case 200: reason = "OK"
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 503: reason = "Service Unavailable"
        default: reason = "Status"
        }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        for (name, value) in response.headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            completion()
        })
    }

    // MARK: - Parsing

    /// Whether the buffer's header section is already unreadable — a bad
    /// request line or an oversized header block — so the connection can be
    /// answered 400 without waiting for more bytes.
    private static func headersMalformed(_ buffer: Data) -> Bool {
        guard let terminator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes
        }
        let headerSection = buffer[..<terminator.lowerBound]
        if headerSection.count > maxHeaderBytes { return true }
        guard let headerText = String(data: headerSection, encoding: .utf8) else { return true }
        let lines = headerText.components(separatedBy: "\r\n")
        return lines[0].split(separator: " ").count != 3
    }

    /// A complete request, or nil while more bytes are still needed.
    private static func parse(_ buffer: Data) -> Request? {
        guard let terminator = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerSection = buffer[..<terminator.lowerBound]
        guard headerSection.count <= maxHeaderBytes,
              let headerText = String(data: headerSection, encoding: .utf8)
        else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let bodyStart = terminator.upperBound
        let bodyLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard bodyLength >= 0, bodyLength <= maxBodyBytes else { return nil }
        guard buffer.count - bodyStart >= bodyLength else { return nil }
        let body = buffer[bodyStart ..< bodyStart + bodyLength]
        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: Data(body)
        )
    }

    /// The `Enc` and `KV` parameters of a `MediaBrowser` Authorization
    /// header: the sealed credential a Jelly Jams client presents, and the
    /// key generation it claims. Base64url carries no quote or comma, so
    /// the parameters parse with the same plain scan Jellyfin's scheme
    /// invites — and a plaintext `Token=` header (any other speaker) parses
    /// as no credential at all.
    struct PresentedCredential: Equatable, Sendable {
        let packed: String
        let keyVersion: Int
    }

    static func credential(fromAuthorization header: String?) -> PresentedCredential? {
        guard let header, header.hasPrefix("MediaBrowser"),
              let packed = parameter("Enc", in: header), !packed.isEmpty,
              let claimed = parameter("KV", in: header), let keyVersion = Int(claimed)
        else { return nil }
        return PresentedCredential(packed: packed, keyVersion: keyVersion)
    }

    private static func parameter(_ name: String, in header: String) -> String? {
        guard let range = header.range(of: "\(name)=\"") else { return nil }
        let rest = header[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

/// The client side of the handover API: one request over `NWConnection`,
/// resolved straight from a Bonjour browse result (or a host/port in tests).
/// Raw TCP keeps it clear of ATS and of any URL-resolution dance — the
/// endpoint the browser found is the endpoint the request goes to.
enum HandoverHTTPClient {
    struct Response: Sendable {
        let status: Int
        let body: Data
        /// Response headers, names lowercased.
        var headers: [String: String] = [:]
    }

    /// One request's receive state, confined to the call's queue.
    private final class ReceiveState: @unchecked Sendable {
        var buffer = Data()
    }

    static func get(
        endpoint: NWEndpoint,
        path: String,
        token: String,
        timeout: TimeInterval = 5
    ) async throws -> Response {
        try await send(method: "GET", endpoint: endpoint, path: path, token: token, body: nil, timeout: timeout)
    }

    static func post(
        endpoint: NWEndpoint,
        path: String,
        token: String,
        body: Data? = nil,
        timeout: TimeInterval = 5
    ) async throws -> Response {
        try await send(method: "POST", endpoint: endpoint, path: path, token: token, body: body, timeout: timeout)
    }

    private static func send(
        method: String,
        endpoint: NWEndpoint,
        path: String,
        token: String,
        body: Data?,
        timeout: TimeInterval
    ) async throws -> Response {
        // The one choke point where a token becomes a credential: every
        // caller hands over its plain token and never sees it again. A
        // build without the release key has no handover to speak of.
        guard let key = HandoverKeys.configured, let sealed = key.pack(token: token) else {
            throw HandoverError.credentialUnavailable
        }
        let connection = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "net.aseriesoftubes.JellyJams.handover.client")
        let state = ReceiveState()
        return try await withCheckedThrowingContinuation { continuation in
            let resume = OneShot<Response> { result in
                connection.cancel()
                continuation.resume(with: result)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                resume.resume(.failure(HandoverError.timedOut))
            }
            connection.stateUpdateHandler = { connectionState in
                switch connectionState {
                case .ready:
                    var head = "\(method) \(path) HTTP/1.1\r\n"
                    head += "Host: handover.local\r\n"
                    head += "Authorization: MediaBrowser Enc=\"\(sealed)\", KV=\"\(key.version)\"\r\n"
                    head += "Connection: close\r\n"
                    if let body {
                        head += "Content-Type: application/json\r\n"
                        head += "Content-Length: \(body.count)\r\n"
                    }
                    head += "\r\n"
                    var payload = Data(head.utf8)
                    if let body { payload.append(body) }
                    connection.send(content: payload, completion: .contentProcessed { error in
                        if let error { resume.resume(.failure(error)) }
                    })
                case .failed(let error):
                    resume.resume(.failure(error))
                case .cancelled:
                    resume.resume(.failure(HandoverError.connectionFailed))
                default:
                    break
                }
            }
            @Sendable func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    queue.async {
                        if let data, !data.isEmpty { state.buffer.append(data) }
                        if isComplete || error != nil {
                            if let response = parseResponse(state.buffer) {
                                resume.resume(.success(response))
                            } else {
                                resume.resume(.failure(error ?? HandoverError.malformedResponse))
                            }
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

    /// Parses a full response once the connection has closed: status line,
    /// headers, and the body (Content-Length when present, else everything
    /// after the header terminator).
    private static func parseResponse(_ buffer: Data) -> Response? {
        guard let terminator = buffer.range(of: Data("\r\n\r\n".utf8)),
              let headerText = String(data: buffer[..<terminator.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        let statusLine = lines[0].split(separator: " ")
        guard statusLine.count >= 2, let status = Int(statusLine[1]) else { return nil }
        var headers: [String: String] = [:]
        var contentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
            if name == "content-length" { contentLength = Int(value) }
        }
        let bodyStart = terminator.upperBound
        let body: Data
        if let contentLength {
            guard buffer.count - bodyStart >= contentLength else { return nil }
            body = buffer[bodyStart ..< bodyStart + contentLength]
        } else {
            body = buffer[bodyStart...]
        }
        return Response(status: status, body: Data(body), headers: headers)
    }
}
