import Foundation
import XCTest
@testable import JellyJams

@MainActor
final class FavouriteStoreTests: XCTestCase {
    override func tearDown() {
        URLProtocolStub.handler = nil
        URLProtocolStub.responseDelay = nil
        super.tearDown()
    }

    func testAnUntouchedItemReportsTheSnapshotItArrivedWith() {
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())

        XCTAssertTrue(store.isFavourite(favouritedItem(id: "a")))
        XCTAssertFalse(store.isFavourite(TestFixtures.item(id: "b")))
    }

    func testTogglingIsVisibleBeforeTheServerAnswers() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        store.toggle(track)

        XCTAssertTrue(store.isFavourite(track), "The heart must fill on tap, not on response")
        XCTAssertTrue(store.isBusy(track))

        // Let the write land before the stub is torn down, so it can't be
        // recorded against a later test's handler.
        try await waitForWrites(store, item: track)
    }

    /// The regression this store exists for. A grid cell that scrolls off
    /// screen is rebuilt from the item it was handed, whose snapshot still says
    /// "not favourited" — the heart used to empty itself.
    func testAChangeSurvivesTheItemBeingRebuiltFromItsOriginalSnapshot() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let onScreen = TestFixtures.item(id: "album")

        store.toggle(onScreen)
        try await waitForWrites(store, item: onScreen)

        let rebuilt = TestFixtures.item(id: "album")
        XCTAssertTrue(store.isFavourite(rebuilt))
    }

    /// The same track reaches the screen through several unrelated requests.
    /// Favouriting it in one place has to show everywhere.
    func testTheSameItemFetchedTwoWaysAgrees() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let fromSongsList = TestFixtures.item(id: "song", name: "Song")
        let fromSearch = TestFixtures.item(id: "song", name: "Song")

        store.toggle(fromSongsList)
        try await waitForWrites(store, item: fromSongsList)

        XCTAssertTrue(store.isFavourite(fromSearch))
    }

    func testUnfavouritingAnItemTheServerSaysIsFavourited() async throws {
        let recorder = stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = favouritedItem(id: "a")

        store.toggle(track)
        try await waitForWrites(store, item: track)

        XCTAssertFalse(store.isFavourite(track))
        XCTAssertEqual(recorder.all.map(\.method), ["DELETE"])
    }

    func testFavouritingSendsAWriteForThatItem() async throws {
        let recorder = stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        store.toggle(track)
        try await waitForWrites(store, item: track)

        XCTAssertEqual(recorder.all.map(\.method), ["POST"])
        XCTAssertEqual(recorder.all.first?.path, "/jellyfin/UserFavoriteItems/a")
    }

    func testAFailedWriteRestoresTheStateAndReportsWhy() async throws {
        stubWrites(statusCode: 500)
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        store.toggle(track)
        XCTAssertTrue(store.isFavourite(track))
        try await waitForWrites(store, item: track)

        XCTAssertFalse(store.isFavourite(track), "An unsent change must not be left on screen")
        XCTAssertNotNil(store.errorMessage)
    }

    func testAFailedWriteRevealsAnUpdateFromAnotherDevice() async throws {
        stubWrites(statusCode: 500)
        URLProtocolStub.responseDelay = { _ in 0.1 }
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let song = TestFixtures.item(id: "song")
        store.toggle(song)
        store.apply(UserDataChanges([.init(isFavorite: true, itemID: "song", key: "key")]))
        try await waitForWrites(store, item: song)

        XCTAssertTrue(store.isFavourite(song), "The other device's successful write survives our rollback")
        XCTAssertNotNil(store.errorMessage)
    }

    func testRevalidationCannotUndoANewerTapOrLiveUpdate() async throws {
        let requests = RequestRecorder()
        URLProtocolStub.responseDelay = { $0.url?.path.hasSuffix("/Items") == true ? 0.15 : 0 }
        URLProtocolStub.handler = { request in
            requests.record(request)
            let result = request.url?.path.hasSuffix("/Items") == true
                ? #"{"Items":[{"Id":"a","UserData":{"Key":"a","IsFavorite":false}},{"Id":"b","UserData":{"Key":"b","IsFavorite":false}}]}"#
                : #"{"Key":"a"}"#
            return (try emptyResponse(for: request, statusCode: 200), Data(result.utf8))
        }
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let song = TestFixtures.item(id: "a")
        store.apply(UserDataChanges([.init(isFavorite: false, key: "a"), .init(isFavorite: false, key: "b")]))
        let check = Task { await store.revalidate() }
        let started = await awaitEventually { requests.count(forPath: "/jellyfin/Items") == 1 }
        XCTAssertTrue(started)
        store.toggle(song)
        store.apply(UserDataChanges([.init(isFavorite: true, key: "b")]))
        try await waitForWrites(store, item: song)
        await check.value
        XCTAssertTrue(store.isFavourite(song))
        XCTAssertTrue(store.isFavourite(TestFixtures.item(id: "b")))
    }

    /// Rolling back has to restore the previous entry, not just write `false`:
    /// an item the user favourited earlier and failed to unfavourite now must
    /// stay favourited.
    func testAFailedWriteRestoresTheEarlierChangeRatherThanTheSnapshot() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")
        store.toggle(track)
        try await waitForWrites(store, item: track)
        XCTAssertTrue(store.isFavourite(track))

        stubWrites(statusCode: 500)
        store.toggle(track)
        try await waitForWrites(store, item: track)

        XCTAssertTrue(store.isFavourite(track))
    }

    /// Two affordances for the same item used to hold the value and the
    /// in-flight guard separately, so a second tap could clobber the first.
    func testASecondTapIsIgnoredWhileTheFirstWriteIsInFlight() async throws {
        let recorder = stubWrites()
        URLProtocolStub.responseDelay = { _ in 0.15 }
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        store.toggle(track)
        store.toggle(track)
        store.toggle(track)
        try await waitForWrites(store, item: track)

        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertTrue(store.isFavourite(track))
    }

    func testSignOutDiscardsTheChangesMadeByThatAccount() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")
        store.toggle(track)
        try await waitForWrites(store, item: track)

        store.configure(client: nil)

        XCTAssertFalse(store.isFavourite(track))
        XCTAssertNil(store.errorMessage)
    }

    func testReconfiguringWithTheSameClientKeepsTheChanges() async throws {
        stubWrites()
        let client = TestFixtures.stubbedClient()
        let store = FavouriteStore()
        store.configure(client: client)
        let track = TestFixtures.item(id: "a")
        store.toggle(track)
        try await waitForWrites(store, item: track)

        store.configure(client: client)

        XCTAssertTrue(store.isFavourite(track), "A redundant configure must not wipe session state")
    }

    func testTogglingWhileSignedOutReportsInsteadOfFailingSilently() {
        let store = FavouriteStore()

        store.toggle(TestFixtures.item(id: "a"))

        XCTAssertEqual(store.errorMessage, JellyfinError.notAuthenticated.errorDescription)
        XCTAssertFalse(store.isFavourite(TestFixtures.item(id: "a")))
    }

    func testAnItemWithNoIdentifierCannotBeFavourited() {
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let anonymous = BaseItemDto(name: "No id", type: .audio)

        store.toggle(anonymous)

        XCTAssertEqual(store.errorMessage, JellyfinError.missingItemIdentifier.errorDescription)
        XCTAssertFalse(store.isBusy(anonymous))
    }

    func testDismissingTheErrorClearsIt() {
        let store = FavouriteStore()
        store.toggle(TestFixtures.item(id: "a"))
        XCTAssertNotNil(store.errorMessage)

        store.dismissError()

        XCTAssertNil(store.errorMessage)
    }

    func testChangesToOneItemDoNotAffectAnother() async throws {
        stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let first = TestFixtures.item(id: "a")
        let second = TestFixtures.item(id: "b")

        store.toggle(first)
        try await waitForWrites(store, item: first)

        XCTAssertTrue(store.isFavourite(first))
        XCTAssertFalse(store.isFavourite(second))
        XCTAssertFalse(store.isBusy(second))
    }

    // MARK: - Explicit writes

    /// Siri's "Love this song" needs the write confirmed before it speaks:
    /// the explicit setter awaits the server, unlike the optimistic tap.
    func testSetFavouriteAwaitsTheServerAndConfirmsTheState() async throws {
        let recorder = stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        try await store.setFavourite(track, to: true)

        XCTAssertTrue(store.isFavourite(track))
        XCTAssertFalse(store.isBusy(track), "The write has landed by the time it returns")
        XCTAssertEqual(recorder.all.map(\.method), ["POST"])
    }

    func testSetFavouriteToTheStateItAlreadyHoldsSendsNothing() async throws {
        let recorder = stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = favouritedItem(id: "a")

        try await store.setFavourite(track, to: true)

        XCTAssertTrue(store.isFavourite(track))
        XCTAssertTrue(recorder.all.isEmpty)
    }

    func testSetFavouriteCanRemoveALove() async throws {
        let recorder = stubWrites()
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = favouritedItem(id: "a")

        try await store.setFavourite(track, to: false)

        XCTAssertFalse(store.isFavourite(track))
        XCTAssertEqual(recorder.all.map(\.method), ["DELETE"])
    }

    /// A refused write throws for the caller to report in its own voice, and
    /// leaves neither a pending flag nor a phantom favourite behind.
    func testAFailedSetFavouriteThrowsAndRestoresTheState() async throws {
        stubWrites(statusCode: 500)
        let store = FavouriteStore()
        store.configure(client: TestFixtures.stubbedClient())
        let track = TestFixtures.item(id: "a")

        do {
            try await store.setFavourite(track, to: true)
            XCTFail("Expected the refused write to throw")
        } catch {
            XCTAssertFalse(error.isCancellation)
        }

        XCTAssertFalse(store.isFavourite(track), "An unsent change must not be left on screen")
        XCTAssertFalse(store.isBusy(track))
        XCTAssertNil(store.errorMessage, "The caller reports the failure, not the store's alert")
    }

    // MARK: - Helpers

    private func favouritedItem(id: String) -> BaseItemDto {
        TestFixtures.item(id: id, isFavourite: true)
    }

    @discardableResult
    private func stubWrites(statusCode: Int = 200) -> RequestRecorder {
        let recorder = RequestRecorder()
        URLProtocolStub.handler = { request in
            recorder.record(request)
            return (try emptyResponse(for: request, statusCode: statusCode), Data(#"{"Key":"k"}"#.utf8))
        }
        return recorder
    }

    private func waitForWrites(
        _ store: FavouriteStore,
        item: BaseItemDto,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0 ..< 400 {
            if !store.isBusy(item) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Favourite write never finished", file: file, line: line)
    }
}
