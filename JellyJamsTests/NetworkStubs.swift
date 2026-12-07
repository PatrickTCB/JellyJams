import Foundation
import XCTest
@testable import JellyJams

/// A stubbed URL loader shared by the networking tests. Install a handler,
/// then point a ``JellyfinService`` at it with ``TestFixtures/stubbedClient()``.
final class URLProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    /// Optional per-request delivery delay. Callbacks are scheduled rather than
    /// blocking the loading thread, so a slow response can't stall the others.
    nonisolated(unsafe) static var responseDelay: ((URLRequest) -> TimeInterval)?
    /// Sees each task as its request starts — for what only the task carries,
    /// like its description.
    nonisolated(unsafe) static var taskObserver: ((URLSessionTask) -> Void)?

    private let stopped = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let task { Self.taskObserver?(task) }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let delay = Self.responseDelay?(request) ?? 0
        let outcome = Result { try handler(request) }
        guard delay > 0 else {
            deliver(outcome)
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.deliver(outcome)
        }
    }

    override func stopLoading() {
        stopped.lock()
        isStopped = true
        stopped.unlock()
    }

    private func deliver(_ outcome: Result<(HTTPURLResponse, Data), Error>) {
        stopped.lock()
        let cancelled = isStopped
        stopped.unlock()
        guard !cancelled else { return }

        switch outcome {
        case .success(let (response, data)):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

/// A snapshot of an outgoing request. `URLProtocol` moves bodies onto a
/// one-shot stream, so the payload is captured eagerly at record time.
struct RecordedRequest: Sendable {
    let url: URL?
    let path: String
    let method: String
    let contentType: String?
    let body: Data
    private let query: [URLQueryItem]

    init(_ request: URLRequest) {
        url = request.url
        let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        path = components?.path ?? ""
        method = request.httpMethod ?? ""
        contentType = request.value(forHTTPHeaderField: "Content-Type")
        query = components?.queryItems ?? []
        body = RecordedRequest.readBody(of: request)
    }

    func value(for name: String) -> String? {
        query.last { $0.name == name }?.value
    }

    /// A field of an `application/x-www-form-urlencoded` body, decoded the
    /// way a server's form parser reads it: `+` is a space, and the
    /// percent-escapes resolve as UTF-8.
    func formValue(for name: String) -> String? {
        Self.field(name, in: String(decoding: body, as: UTF8.self))
    }

    /// A query parameter as the backend reads it. `value(for:)` decodes
    /// through `URLComponents`, which keeps a bare `+` as itself; a
    /// server's query parser decodes like a form parser, `+` as a space.
    func serverQueryValue(for name: String) -> String? {
        Self.field(name, in: url?.query(percentEncoded: true) ?? "")
    }

    private static func field(_ name: String, in encoded: String) -> String? {
        func decode(_ text: Substring) -> String? {
            text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        }
        return encoded
            .split(separator: "&")
            .map { $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false) }
            .last { decode($0[0]) == name }
            .flatMap { $0.count > 1 ? decode($0[1]) : "" }
    }

    /// Flattens a repeated or comma-delimited query parameter into its values.
    func values(for name: String) -> [String] {
        query
            .filter { $0.name == name }
            .compactMap(\.value)
            .flatMap { $0.split(separator: ",").map(String.init) }
    }

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// Collects every stubbed request; the URL loading system calls back off the
/// test's thread, so access is lock-protected.
final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RecordedRequest] = []

    func record(_ request: URLRequest) {
        let recorded = RecordedRequest(request)
        lock.lock()
        storage.append(recorded)
        lock.unlock()
    }

    var all: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func count(forPath path: String) -> Int {
        all.filter { $0.path == path }.count
    }
}

/// Collects the `POST /control` commands a stand-in handover source receives.
actor ControlRecorder {
    var commands: [HandoverControl] = []
    func record(_ command: HandoverControl) { commands.append(command) }
}

let emptyItemsPayload = Data(#"{"Items":[],"TotalRecordCount":0,"StartIndex":0}"#.utf8)

/// Builds an items payload from `(id, type)` pairs. The name matches the id, so
/// assertions can identify an item from either.
func itemsPayload(_ items: [(id: String, type: String)]) -> Data {
    let encoded = items
        .map { #"{"Id":"\#($0.id)","Name":"\#($0.id)","Type":"\#($0.type)"}"# }
        .joined(separator: ",")
    return Data(#"{"Items":[\#(encoded)],"TotalRecordCount":\#(items.count),"StartIndex":0}"#.utf8)
}

/// Same, but each item also carries an `AlbumArtists` attribution — as server
/// album payloads do, which is what artist derivation reads.
func itemsPayload(_ items: [(id: String, type: String, artist: String)]) -> Data {
    let encoded = items
        .map { #"{"Id":"\#($0.id)","Name":"\#($0.id)","Type":"\#($0.type)","AlbumArtists":[{"Id":"\#($0.artist)","Name":"\#($0.artist)"}]}"# }
        .joined(separator: ",")
    return Data(#"{"Items":[\#(encoded)],"TotalRecordCount":\#(items.count),"StartIndex":0}"#.utf8)
}

/// A single item payload, as returned by the item-by-id lookup endpoint
/// (which responds with a bare `BaseItemDto`, not an `Items` wrapper).
func singleItemPayload(id: String, type: String) -> Data {
    Data(#"{"Id":"\#(id)","Name":"\#(id)","Type":"\#(type)"}"#.utf8)
}

/// Builds an items payload containing one playlist per supplied identifier.
func playlistsPayload(ids: [String]) -> Data {
    let items = ids
        .map { #"{"Id":"\#($0)","Name":"\#($0)","Type":"Playlist"}"# }
        .joined(separator: ",")
    return Data(#"{"Items":[\#(items)],"TotalRecordCount":\#(ids.count),"StartIndex":0}"#.utf8)
}

/// A `GET /bans` body in the backend's own shape: whole Jellyfin DTOs keyed
/// by the type that was banned. The artists arrive out of order for sorting
/// to fix, the dates carry three- and seven-digit fractionals for the
/// SDK-lenient decoder to chew, and `MusicGenre` stands for the kinds the
/// app ignores rather than chokes on.
let bansPayload = Data(
    """
    {"Items":{
      "MusicArtist":[
        {"Id":"artist-2","Name":"Zara","Type":"MusicArtist","SortName":"zara"},
        {"Id":"artist-1","Name":"alpha","Type":"MusicArtist","SortName":"alpha"}
      ],
      "MusicAlbum":[
        {"Id":"album-1","Name":"Bad Songs","Type":"MusicAlbum","AlbumArtist":"Bad Artist","DateCreated":"2026-02-12T13:49:07.876Z"}
      ],
      "Audio":[
        {"Id":"song-1","Name":"Ban Me Too","Type":"Audio","Album":"Bad Songs","AlbumId":"album-1","Artists":["Bad Artist","Worse Artist"],"ArtistItems":[{"Id":"artist-1","Name":"Bad Artist"},{"Id":"artist-2","Name":"Worse Artist"}],"DateCreated":"2026-03-17T16:54:16.2284331Z"}
      ],
      "MusicGenre":[
        {"Id":"genre-1","Name":"Shoegaze","Type":"MusicGenre"}
      ]},
     "Success":true,"AlreadyBanned":true}
    """.utf8
)

func emptyResponse(for request: URLRequest, statusCode: Int) throws -> HTTPURLResponse {
    try XCTUnwrap(
        HTTPURLResponse(
            url: try XCTUnwrap(request.url),
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )
    )
}

/// Polls a main-actor condition until it holds or the timeout passes — for
/// state that lands asynchronously (a monitor's first poll, a listener
/// becoming ready). Answers whether the condition held at the end.
@MainActor
func awaitEventually(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
