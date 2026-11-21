import XCTest
@testable import MusicCore

final class TrackListSnapshotTests: XCTestCase {
    func testPlaybackNavigationUsesNewVisibleOrderWithoutCachedMetadata() {
        let original = TrackListSnapshot(ids: ["track10", "track2", "track1"], query: LibraryQuery())
        let sorted = TrackListSnapshot(ids: ["track1", "track2", "track10"], query: LibraryQuery(sort: .album))
        XCTAssertEqual(original.playbackNeighbor(of: "track2", movingForward: true, repeatAll: false), "track1")
        XCTAssertEqual(sorted.playbackNeighbor(of: "track2", movingForward: true, repeatAll: false), "track10")
        XCTAssertEqual(sorted.playbackNeighbor(of: "track2", movingForward: false, repeatAll: false), "track1")
        XCTAssertNil(sorted.playbackNeighbor(of: "track10", movingForward: true, repeatAll: false))
        XCTAssertEqual(sorted.playbackNeighbor(of: "track10", movingForward: true, repeatAll: true), "track1")
        XCTAssertEqual(sorted.playbackNeighbor(of: "track1", movingForward: false, repeatAll: true), "track1")
        XCTAssertEqual(sorted.playbackNeighbor(of: "filtered-out", movingForward: true, repeatAll: false), "track1")
        XCTAssertEqual(sorted.playbackNeighbor(of: nil, movingForward: false, repeatAll: false), "track1")
        XCTAssertNil(TrackListSnapshot().playbackNeighbor(of: "track1", movingForward: true, repeatAll: true))
    }

    func testCacheRejectsWrongRowsAndBoundsResidentPages() {
        let tracks = (0..<1300).map { Track(id: String($0), path: "/\($0).mp3", title: String($0)) }
        var snapshot = TrackListSnapshot(ids: tracks.map(\.id), query: LibraryQuery())
        for page in 0..<10 {
            let start = page * TrackListSnapshot.pageSize
            XCTAssertTrue(snapshot.store(Array(tracks[start..<min(start + 128, tracks.count)]), on: page))
        }
        XCTAssertEqual(snapshot.pages.count, 8)
        XCTAssertNil(snapshot.track(at: 0))
        XCTAssertEqual(snapshot.track(at: 1152)?.id, "1152")
        XCTAssertFalse(snapshot.store(Array(tracks[0..<128]), on: 2))
        XCTAssertEqual(snapshot.track(at: 256)?.id, "256")
        XCTAssertFalse(snapshot.store([], on: Int.max))
        XCTAssertEqual(snapshot.selectedIDs(at: IndexSet([0, 1299, 9999])), ["0", "1299"])
    }

    func testViewportFollowsIdentityAndClampsAfterDeletion() {
        let old = ["a", "b", "c", "d", "e"]
        let new = ["x", "a", "b", "c", "d", "e"]
        let indices = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($0.element, $0.offset) })
        let shifted = TrackListViewport(oldTop: 2, visibleRows: 2, previousIDs: old, newIndices: indices, count: new.count, sameQuery: true)
        XCTAssertEqual(shifted.top, 3)
        let deleted = TrackListViewport(oldTop: 4, visibleRows: 2, previousIDs: old, newIndices: ["a": 0], count: 1, sameQuery: true)
        XCTAssertEqual(deleted.top, 0)
        let changedQuery = TrackListViewport(oldTop: 2, visibleRows: 2, previousIDs: old, newIndices: indices, count: new.count, sameQuery: false)
        XCTAssertEqual(changedQuery.top, 0)
    }

    func testNeededPagesHandlesEmptyNegativeAndLargeViewport() {
        XCTAssertEqual(TrackListSnapshot.neededPages(top: 0, visibleRows: 20, count: 0), [])
        XCTAssertEqual(TrackListSnapshot.neededPages(top: -1, visibleRows: 20, count: 10), [0])
        XCTAssertEqual(TrackListSnapshot.neededPages(top: 127, visibleRows: 5, count: 1000), [0, 1])
        XCTAssertEqual(TrackListSnapshot.neededPages(top: 0, visibleRows: Int.max, count: 10000), [0, 1, 2, 3])
    }

    func testLiveRankingRefreshPreservesViewIdentitySelectionAndScrollAnchor() {
        let oldIDs = ["a", "b", "c", "d", "e"]
        let newIDs = ["d", "b", "a", "c", "e"]
        let oldQuery = LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: oldIDs)
        let newQuery = LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: newIDs)
        XCTAssertNotEqual(oldQuery, newQuery, "Stale membership snapshots must remain distinguishable")
        XCTAssertTrue(newQuery.isSameView(as: oldQuery))
        let snapshot = TrackListSnapshot(ids: oldIDs, query: oldQuery)
        let selected = snapshot.selectedIDs(at: IndexSet([0, 2]))
        let indices = Dictionary(uniqueKeysWithValues: newIDs.enumerated().map { ($0.element, $0.offset) })
        XCTAssertEqual(IndexSet(selected.compactMap { indices[$0] }), IndexSet([2, 3]))
        let viewport = TrackListViewport(oldTop: 2, visibleRows: 2, previousIDs: oldIDs, newIndices: indices,
                                         count: newIDs.count, sameQuery: newQuery.isSameView(as: oldQuery))
        XCTAssertEqual(viewport.top, 3, "The same track should remain at the top after its rank changes")
    }

    func testViewIdentityStillDistinguishesNavigationSearchAndSorting() {
        let base = LibraryQuery(mostPlayedIDs: ["a"])
        XCTAssertTrue(base.isSameView(as: LibraryQuery(mostPlayedIDs: [])))
        XCTAssertFalse(base.isSameView(as: nil))
        XCTAssertFalse(base.isSameView(as: LibraryQuery()))
        XCTAssertFalse(base.isSameView(as: LibraryQuery(search: "song", mostPlayedIDs: ["a"])))
        XCTAssertFalse(base.isSameView(as: LibraryQuery(playlistID: "playlist", mostPlayedIDs: ["a"])))
        XCTAssertFalse(base.isSameView(as: LibraryQuery(tagID: "tag", mostPlayedIDs: ["a"])))
        XCTAssertFalse(base.isSameView(as: LibraryQuery(sort: .artist, mostPlayedIDs: ["a"])))
        XCTAssertFalse(base.isSameView(as: LibraryQuery(ascending: false, mostPlayedIDs: ["a"])))
    }
}
