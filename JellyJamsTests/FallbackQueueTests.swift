import XCTest
@testable import JellyJams

/// The "play something with nothing named" queue: favourite songs first, a
/// shuffle of everything as the fallback. Drives ``FavouriteSongsPlaylist``
/// and serves as ``DefaultPlaybackResolver``'s fallback for open-ended Siri
/// play requests when no default playback setting is configured.
final class FallbackQueueTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        super.tearDown()
    }

    /// Answers every stubbed request, switching payloads on whether the
    /// request filters to favourites.
    private func installStub(favouriteIds: [String], otherIds: [String]) {
        URLProtocolStub.handler = { request in
            let isFavourites = request.url?.absoluteString.contains("IsFavorite") == true
            let ids = isFavourites ? favouriteIds : otherIds
            let payload = itemsPayload(ids.map { (id: $0, type: "Audio") })
            return (try emptyResponse(for: request, statusCode: 200), payload)
        }
    }

    func testFallbackQueuePrefersFavouriteSongs() async throws {
        installStub(favouriteIds: ["fav-1", "fav-2"], otherIds: ["all-1"])

        let queue = try await PlayerController.fallbackQueue(client: TestFixtures.stubbedClient())

        XCTAssertEqual(Set(queue.compactMap(\.id)), ["fav-1", "fav-2"])
    }

    func testFallbackQueueFallsBackToAllSongsWhenNothingIsFavourited() async throws {
        installStub(favouriteIds: [], otherIds: ["all-1", "all-2"])

        let queue = try await PlayerController.fallbackQueue(client: TestFixtures.stubbedClient())

        XCTAssertEqual(Set(queue.compactMap(\.id)), ["all-1", "all-2"])
    }
}
