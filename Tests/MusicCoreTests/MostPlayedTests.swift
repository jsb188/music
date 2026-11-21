import Foundation
import Testing
@testable import MusicCore

struct MostPlayedTests {
    private func seed(_ store: LibraryStore, ids: [String], unavailable: Set<String> = []) async throws {
        let tracks = ids.map { id in
            let track = Track(id: id, path: "/music/\(id).m4a", title: id, isAvailable: !unavailable.contains(id))
            return ScannedTrack(track: track, fingerprint: FileFingerprint(path: track.path, fileIdentity: id, size: 1, modified: 1))
        }
        try await store.importBatch(tracks, root: "/music", generation: "seed")
    }

    @Test func percentageUsesAvailablePositivePlayTracksBeforeSearch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMostPlayed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, ids: ["A", "B", "C", "D", "E", "F"], unavailable: ["E"])
        let totals = [ListeningTotal(trackID: "missing", seconds: 1000), ListeningTotal(trackID: "E", seconds: 999), ListeningTotal(trackID: "D", seconds: 70), ListeningTotal(trackID: "B", seconds: 90), ListeningTotal(trackID: "A", seconds: 100), ListeningTotal(trackID: "A", seconds: 100), ListeningTotal(trackID: "C", seconds: 80), ListeningTotal(trackID: "F", seconds: 0)]
        let ids = try await store.mostPlayedTrackIDs(totals: totals)
        #expect(ids == ["A", "B", "C"])
        #expect(try await store.mostPlayedTrackIDs(totals: totals, topPercent: 25) == ["A"])
        #expect(try await store.mostPlayedTrackIDs(totals: totals, topPercent: 100) == ["A", "B", "C", "D"])
        let query = LibraryQuery(search: "B", sort: .mostPlayed, ascending: false, mostPlayedIDs: ids)
        #expect(try await store.trackCount(query: query) == 1)
        #expect(try await store.trackIDs(query: query) == ["B"])
        #expect(try await store.queryTracks(query: query).map(\.id) == ["B"])
        #expect(try await store.queueTracks(query: query).map(\.id) == ["B"])
    }

    @Test func rankedViewSupportsColumnSortsFiltersAndEmptyMembership() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMostPlayedSort-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, ids: ["A", "B", "C", "D"])
        var query = LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: ["C", "A", "B", "C"])
        #expect(try await store.trackIDs(query: query) == ["C", "A", "B"])
        query.sort = .title; query.ascending = true
        #expect(try await store.trackIDs(query: query) == ["A", "B", "C"])
        let tag = try await store.createTag(name: "Keep")
        try await store.setTag(id: tag.id, trackIDs: ["A", "C", "D"], present: true)
        let playlist = try await store.createPlaylist(name: "Keep")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["B", "A"])
        query.tagID = tag.id; query.playlistID = playlist.id
        #expect(try await store.trackIDs(query: query) == ["A"])
        query.mostPlayedIDs = []
        #expect(try await store.trackCount(query: query) == 0)
        #expect(try await store.queueTracks(query: query).isEmpty)
        #expect(try await store.trackCount() == 4)
    }

    @Test func rankingsBeyondSQLiteParameterLimitKeepPagingAndQueueOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMostPlayedLarge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        let ids = (0..<1205).map { String(format: "%04d", $0) }
        try await seed(store, ids: ids)
        let ranked = Array(ids.reversed())
        let query = LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: ranked)
        #expect(try await store.trackCount(query: query) == ids.count)
        #expect(try await store.trackIDs(query: query) == ranked)
        #expect(try await store.queryTracks(query: query, offset: 1000, limit: 10).map(\.id) == Array(ranked[1000..<1010]))
        #expect(try await store.queueTracks(query: query).map(\.id) == ranked)
        let tied = ids.map { ListeningTotal(trackID: $0, seconds: 1) }
        #expect(try await store.mostPlayedTrackIDs(totals: tied).count == 904)
        #expect(try await store.mostPlayedTrackIDs(totals: tied).first == "0000")
    }

    @Test func invalidTotalsAreExcludedAndUnavailableTracksLeaveExistingSnapshots() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMostPlayedAvailability-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, ids: ["A", "B", "C"])
        let invalid = [ListeningTotal(trackID: "A", seconds: .nan), ListeningTotal(trackID: "B", seconds: .infinity), ListeningTotal(trackID: "C", seconds: -1)]
        #expect(try await store.mostPlayedTrackIDs(totals: invalid).isEmpty)
        let query = LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: ["C", "A", "B"])
        try await store.markSeen(["A"], generation: "remaining")
        try await store.finishScan(root: "/music", generation: "remaining", complete: true)
        #expect(try await store.trackCount(query: query) == 1)
        #expect(try await store.trackIDs(query: query) == ["A"])
        #expect(try await store.queueTracks(query: query).map(\.id) == ["A"])
    }

}
