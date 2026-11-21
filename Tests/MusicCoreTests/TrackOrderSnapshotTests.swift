import Foundation
import Testing
@testable import MusicCore

struct TrackOrderSnapshotTests {
    private func makeStore() throws -> (LibraryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicTrackOrder-\(UUID().uuidString)")
        return (try LibraryStore(url: directory.appendingPathComponent("Library.sqlite")), directory)
    }

    private func seed(_ tracks: [Track], into store: LibraryStore) async throws {
        try await store.importBatch(tracks.map {
            ScannedTrack(track: $0, fingerprint: FileFingerprint(path: $0.path, fileIdentity: $0.id, size: 1, modified: 1))
        }, root: "/music", generation: "seed")
    }

    private func tracks(_ ids: [String]) -> [Track] {
        ids.map { Track(id: $0, path: "/music/\($0).m4a", title: $0) }
    }

    @Test func positionLabelsPreserveSmallValuesAndAbbreviateWithoutRounding() {
        for (position, expected) in [(Int.min, ""), (-1, ""), (0, ""), (1, "1"), (9999, "9999"),
                                     (10000, "1.00"), (12345, "1.45"), (99999, "9.99"),
                                     (100001, "1.01"), (Int.max, "9.07")] {
            #expect(playlistPositionLabel(position) == expected)
        }
    }

    @Test func savedPositionsSurviveSearchAndColumnSorting() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(tracks(["A", "B", "C", "D"]), into: store)
        let playlist = try await store.createPlaylist(name: "Saved")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["C", "A", "B", "D"])
        // The stored positions now have a gap; visible numbering must not.
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["A"])
        var query = LibraryQuery(playlistID: playlist.id, sort: .title)
        let sorted = try await store.trackOrderSnapshot(query: query)
        #expect(sorted.ids == ["B", "C", "D"])
        #expect(sorted.positions == ["C": 1, "B": 2, "D": 3])
        query.search = "D"
        let searched = try await store.trackOrderSnapshot(query: query)
        #expect(searched.ids == ["D"])
        #expect(searched.positions == ["D": 3])
        query.search = ""
        query.sort = .position
        query.ascending = false
        let descending = try await store.trackOrderSnapshot(query: query)
        #expect(descending.ids == ["D", "B", "C"])
        #expect(descending.positions == sorted.positions)
        #expect(try await store.trackIDs(query: query) == descending.ids)
        #expect(try await store.queueTracks(query: query).map(\.id) == descending.ids)
        #expect(try await store.queryTracks(query: query, offset: 1, limit: 1).map(\.id) == ["B"])
    }

    @Test func tagRulesKeepSavedOrderAndUnavailablePlaylistMembers() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        var seeded = tracks(["A", "B", "C", "D"])
        seeded[3].isAvailable = false
        try await seed(seeded, into: store)
        let tag = try await store.createTag(name: "Shared", trackIDs: ["A", "B", "C", "D"])
        let playlist = try await store.createPlaylist(name: "Rules", tagIDs: [tag.id])
        try await store.reorderPlaylist(id: playlist.id, orderedIDs: ["D", "C", "A", "B"])
        try await store.setTag(id: tag.id, trackIDs: ["C"], present: false)
        let snapshot = try await store.trackOrderSnapshot(query: LibraryQuery(playlistID: playlist.id, sort: .position))
        #expect(snapshot.ids == ["D", "A", "B"])
        #expect(snapshot.positions == ["D": 1, "A": 2, "B": 3])
        let tagSnapshot = try await store.trackOrderSnapshot(query: LibraryQuery(tagID: tag.id, sort: .position))
        #expect(tagSnapshot.ids == ["A", "B"])
        #expect(tagSnapshot.positions == ["A": 1, "B": 2])
    }

    @Test func libraryAndTagsUseStableTitlePositionsInsteadOfMetadataTrackNumbers() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seeded = [
            Track(id: "z", path: "/music/z.m4a", title: "Bravo", artist: "First", trackNumber: 1),
            Track(id: "b", path: "/music/b.m4a", title: "alpha", artist: "Second", trackNumber: 999),
            Track(id: "a", path: "/music/a.m4a", title: "Alpha", artist: "Third", trackNumber: 0),
            Track(id: "missing", path: "/music/missing.m4a", title: "A", isAvailable: false)
        ]
        try await seed(seeded, into: store)
        var query = LibraryQuery(sort: .artist)
        let library = try await store.trackOrderSnapshot(query: query)
        #expect(library.ids == ["z", "b", "a"])
        #expect(library.positions == ["a": 1, "b": 2, "z": 3])
        query.sort = .position
        query.ascending = false
        let reversed = try await store.trackOrderSnapshot(query: query)
        #expect(reversed.ids == ["z", "b", "a"])
        #expect(try await store.trackIDs(query: query) == reversed.ids)
        let tag = try await store.createTag(name: "Subset", trackIDs: ["a", "z"])
        let filtered = try await store.trackOrderSnapshot(query: LibraryQuery(search: "Bravo", tagID: tag.id, sort: .position))
        #expect(filtered.ids == ["z"])
        #expect(filtered.positions == ["z": 2])
    }

    @Test func mostPlayedPositionsUseLiveRankingAfterAvailabilityAndDeduplication() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        var seeded = tracks(["A", "B", "C", "D"])
        seeded[3].isAvailable = false
        try await seed(seeded, into: store)
        var query = LibraryQuery(sort: .title, mostPlayedIDs: ["C", "D", "absent", "B", "C", "A"])
        let snapshot = try await store.trackOrderSnapshot(query: query)
        #expect(snapshot.ids == ["A", "B", "C"])
        #expect(snapshot.positions == ["C": 1, "B": 2, "A": 3])
        query.search = "A"
        #expect(try await store.trackOrderSnapshot(query: query).positions == ["A": 3])
        query.search = ""
        query.sort = .position
        #expect(try await store.trackOrderSnapshot(query: query).ids == ["C", "B", "A"])
        #expect(try await store.queueTracks(query: query).map(\.id) == ["C", "B", "A"])
        query.sort = .mostPlayed
        query.ascending = true
        #expect(try await store.trackOrderSnapshot(query: query).ids == ["A", "B", "C"])
        query.mostPlayedIDs = []
        #expect(try await store.trackOrderSnapshot(query: query) == TrackOrderSnapshot())
    }

    @Test func recentPositionsKeepNavigationIdentityWhenSortingOtherColumns() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(tracks(["B", "A", "C"]), into: store)
        var query = LibraryQuery(sort: .added, ascending: false)
        #expect(query.isRecentlyAdded)
        query.sort = .title
        query.ascending = true
        #expect(!query.isSameView(as: LibraryQuery()))
        let alphabetical = try await store.trackOrderSnapshot(query: query)
        #expect(alphabetical.ids == ["A", "B", "C"])
        #expect(alphabetical.positions == ["C": 1, "A": 2, "B": 3])
        query.sort = .position
        #expect(try await store.trackOrderSnapshot(query: query).ids == ["C", "A", "B"])
        #expect(try await store.trackIDs(query: query) == ["C", "A", "B"])
        query.ascending = false
        #expect(try await store.queryTracks(query: query).map(\.id) == ["B", "A", "C"])
        #expect(try await store.trackOrderSnapshot(query: query).ids == ["B", "A", "C"])
    }

    @Test func numericPositionSortingCrossesDigitBoundaries() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ids = (1...12).map { "Track \($0)" }
        try await seed(tracks(ids), into: store)
        let playlist = try await store.createPlaylist(name: "Numeric")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ids)
        let ascending = try await store.trackOrderSnapshot(query: LibraryQuery(playlistID: playlist.id, sort: .position))
        let descending = try await store.trackOrderSnapshot(query: LibraryQuery(playlistID: playlist.id, sort: .position, ascending: false))
        #expect(ascending.ids == ids)
        #expect(descending.ids == Array(ids.reversed()))
        #expect(ascending.ids.compactMap { ascending.positions[$0] } == Array(1...12))
        #expect(descending.ids.compactMap { descending.positions[$0] } == Array((1...12).reversed()))
    }

    @Test func positionSearchRemainsBoundAndScopeAware() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed([
            Track(id: "a", path: "/music/a.m4a", title: "A %_needle", artist: "Other"),
            Track(id: "b", path: "/music/b.m4a", title: "B", artist: "%_needle")
        ], into: store)
        let query = LibraryQuery(search: "%_needle", searchScope: .artist, sort: .position)
        #expect(try await store.trackOrderSnapshot(query: query).positions == ["b": 2])
        #expect(try await store.trackOrderSnapshot(query: LibraryQuery(search: "' OR 1=1 --", sort: .position)).ids.isEmpty)
    }

    @Test func cancelledPositionReadsDoNotReturnSnapshots() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(tracks(["A"]), into: store)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await store.trackOrderSnapshot()
                Issue.record("Cancelled position reads must throw")
            } catch is CancellationError { }
            catch { Issue.record("Unexpected position read error: \(error)") }
        }
        await cancelled.value
        #expect(try await store.trackOrderSnapshot().positions == ["A": 1])
    }
}
