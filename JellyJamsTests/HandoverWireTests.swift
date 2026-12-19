import XCTest
@testable import JellyJams

final class HandoverWireTests: XCTestCase {
    func testSnapshotRoundTrips() throws {
        let snapshot = TestFixtures.handoverSnapshot()
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
    }

    /// The preview fields are optional: an older or minimal answer still
    /// decodes, minus the menu's second line.
    func testSnapshotDecodesWithoutPreviewFields() throws {
        var snapshot = TestFixtures.handoverSnapshot()
        snapshot.currentTitle = nil
        snapshot.currentArtist = nil
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
        XCTAssertNil(decoded.currentTitle)
        XCTAssertEqual(decoded.queue, snapshot.queue)
    }

    func testQueueEntryIdentitiesSurviveTheWire() throws {
        let entryIDs = [UUID(), UUID()]
        let snapshot = TestFixtures.handoverSnapshot(entryIDs: entryIDs)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
        XCTAssertEqual(decoded.queue.map(\.entryId), entryIDs)
    }

    /// The Infinite Queue switch rides the snapshot: on, off and absent all
    /// survive the wire, the absent case being what an older source answers
    /// and what stands the controller's button down.
    func testInfiniteQueueSwitchSurvivesTheWire() throws {
        let states: [Bool?] = [true, false, nil]
        for state in states {
            let snapshot = TestFixtures.handoverSnapshot(infiniteQueueEnabled: state)
            let data = try JSONEncoder().encode(snapshot)
            let decoded = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
            XCTAssertEqual(decoded.infiniteQueueEnabled, state)
        }
    }

    /// The listen id rides the snapshot: present and absent both survive the
    /// wire, the absent case being what a source built before listens had
    /// identities answers — additive, so no protocol version bump.
    func testListenIdSurvivesTheWire() throws {
        let ids: [UUID?] = [UUID(), nil]
        for id in ids {
            let snapshot = TestFixtures.handoverSnapshot(listenId: id)
            let data = try JSONEncoder().encode(snapshot)
            let decoded = try JSONDecoder().decode(HandoverSnapshot.self, from: data)
            XCTAssertEqual(decoded.listenId, id)
        }
    }

    func testControlCommandRoundTrips() throws {
        let entryId = UUID()
        let commands = [
            HandoverControl(action: .togglePlayPause),
            HandoverControl(action: .toggleInfiniteQueue),
            HandoverControl(action: .addToQueue, itemIds: ["x", "y"]),
            HandoverControl(action: .removeFromQueue, entryIds: [entryId]),
            HandoverControl(action: .playAt, entryId: entryId),
            HandoverControl(action: .moveQueue, entryIds: [entryId], destinationEntryId: nil),
            HandoverControl(action: .moveQueue, entryIds: [entryId], destinationEntryId: UUID()),
            HandoverControl(
                action: .playItems,
                itemIds: ["x", "y"],
                startIndex: 1,
                shuffled: true,
                source: HandoverSource(id: "album-1", type: "MusicAlbum", name: "New Album")
            ),
        ]
        for command in commands {
            let data = try JSONEncoder().encode(command)
            XCTAssertEqual(try JSONDecoder().decode(HandoverControl.self, from: data), command)
        }
    }

}
