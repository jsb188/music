import Foundation
import Testing
@testable import MusicCore

struct LibraryStoreTests {
    private func store() throws -> LibraryStore {
        try LibraryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("CadenceTests-\(UUID().uuidString)/library.sqlite"))
    }

    private func seed(_ store: LibraryStore, ids: [String] = ["A","B","C","D"]) async throws {
        let tracks = ids.map { id in
            ScannedTrack(track: Track(id: id, path: "/music/\(id).mp3", title: id), fingerprint: FileFingerprint(path: "/music/\(id).mp3", fileIdentity: id, size: 100, modified: 1))
        }
        try await store.importBatch(tracks, root: "/music", generation: "initial")
        try await store.finishScan(root: "/music", generation: "initial", complete: true)
    }

    private func order(_ store: LibraryStore, _ playlist: Playlist) async throws -> [String] {
        try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id))
    }

    @Test func recentlyAddedPreservesImportOrderAcrossRescans() async throws {
        let store = try store()
        try await seed(store, ids: ["B", "A"])
        try await seed(store, ids: ["C", "A", "B"])
        let query = LibraryQuery(sort: .added, ascending: false)
        #expect(try await store.trackIDs(query: query) == ["C", "A", "B"])
        #expect(try await store.queryTracks(query: query, limit: 2).map(\.id) == ["C", "A"])
        #expect(try await store.queueTracks(query: query).map(\.id) == ["C", "A", "B"])
        #expect(try await store.trackIDs(query: LibraryQuery(search: "A", sort: .added, ascending: false)) == ["A"])
    }

    @Test func tagPlaylistPreservesOrderAppendsAndDeduplicates() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "#Focus")
        let second = try await store.createTag(name: "Calm")
        try await store.setTag(id: first.id, trackIDs: ["A","B","C"], present: true)
        try await store.setTag(id: second.id, trackIDs: ["B"], present: true)
        let playlist = try await store.createPlaylist(name: "Work", tagIDs: [first.id,second.id])
        #expect(try await order(store, playlist) == ["A","B","C"])
        try await store.reorderPlaylist(id: playlist.id, orderedIDs: ["C","A","B"])
        try await store.setTag(id: second.id, trackIDs: ["D","A"], present: true)
        #expect(try await order(store, playlist) == ["C","A","B","D"])
        try await store.finishScan(root: "/music", generation: "initial", complete: true)
        #expect(try await order(store, playlist) == ["C","A","B","D"])
    }

    @Test func manualMembershipAndExclusionsSurviveRuleChanges() async throws {
        let store = try store()
        try await seed(store, ids: ["A", "B", "C", "D", "E"])
        let tag = try await store.createTag(name: "Chill")
        // Keep one member tagged while changing the rule's other matches.
        try await store.setTag(id: tag.id, trackIDs: ["A","B","E"], present: true)
        let playlist = try await store.createPlaylist(name: "Mixed", tagIDs: [tag.id])
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["A","C"])
        try await store.setTag(id: tag.id, trackIDs: ["A","B"], present: false)
        #expect(try await order(store, playlist) == ["A","E","C"])
        try await store.setTag(id: tag.id, trackIDs: ["B"], present: true)
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        try await store.setTag(id: tag.id, trackIDs: ["D"], present: true)
        #expect(try await order(store, playlist) == ["A","E","C","D"])
        try await store.restoreExcludedTracks(playlistID: playlist.id)
        #expect(try await order(store, playlist) == ["A","E","C","D","B"])
    }

    @Test func sidebarDropBatchAppendsWithoutChangingSourceOrDuplicatingRules() async throws {
        let store = try store()
        try await seed(store, ids: ["A", "B", "C", "D", "E"])
        let source = try await store.createPlaylist(name: "Source")
        let sourceIDs = ["D", "B", "A", "C"]
        try await store.addToPlaylist(id: source.id, trackIDs: sourceIDs)
        let tag = try await store.createTag(name: "Destination", trackIDs: ["A", "B", "E"])
        let destination = try await store.createPlaylist(name: "Destination", tagIDs: [tag.id])
        try await store.removeFromPlaylist(id: destination.id, trackIDs: ["B"])
        // Saved playlists retain unavailable tracks, which can also be copied.
        try await store.markSeen(["A", "B", "C", "E"], generation: "missing-D")
        try await store.finishScan(root: "/music", generation: "missing-D", complete: true)

        try await store.addToPlaylist(id: destination.id, trackIDs: sourceIDs + ["B", "C"])
        let expected = ["A", "E", "D", "B", "C"]
        #expect(try await order(store, destination) == expected)
        #expect(try await order(store, source) == sourceIDs)
        #expect(try await store.track(id: "D")?.isAvailable == false)

        // Both an existing rule match and the previously excluded match now
        // survive losing their tags because the drop made them manual entries.
        try await store.setTag(id: tag.id, trackIDs: ["A", "B"], present: false)
        #expect(try await order(store, destination) == expected)
        try await store.addToPlaylist(id: destination.id, trackIDs: sourceIDs)
        #expect(try await order(store, destination) == expected)
        #expect(try await order(store, source) == sourceIDs)
    }

    @Test func tagDropExtendsRulesRestoresExcludedMatchesAndPreservesLiveMembership() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A", "B"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B", "C"])
        let playlist = try await store.createPlaylist(name: "Any", tagIDs: [first.id])
        try await store.reorderPlaylist(id: playlist.id, orderedIDs: ["B", "A"])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        let sidebarOrder = try await store.tags()

        try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [second.id, first.id, second.id])
        #expect(try await store.playlists().first?.tagIDs == [first.id, second.id].sorted())
        #expect(try await store.playlists().first?.matchAll == false)
        #expect(try await order(store, playlist) == ["A", "B", "C"])
        #expect(try await store.tags() == sidebarOrder)
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [second.id])
        #expect(try await order(store, playlist) == ["A", "C", "B"])
        try await store.setTag(id: second.id, trackIDs: ["D"], present: true)
        #expect(try await order(store, playlist) == ["A", "C", "B", "D"])
        try await store.setTag(id: second.id, trackIDs: ["C"], present: false)
        #expect(try await order(store, playlist) == ["A", "B", "D"])
    }

    @Test func tagRedropClearsOnlyItsMembersExclusionsInTheDestinationPlaylist() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A", "B"])
        let second = try await store.createTag(name: "Second", trackIDs: ["C", "D"])
        let destination = try await store.createPlaylist(name: "Destination", tagIDs: [first.id, second.id])
        let other = try await store.createPlaylist(name: "Other", tagIDs: [first.id])
        try await store.reorderPlaylist(id: destination.id, orderedIDs: ["D", "A", "C", "B"])
        try await store.removeFromPlaylist(id: destination.id, trackIDs: ["B", "C"])
        try await store.removeFromPlaylist(id: other.id, trackIDs: ["B"])

        try await store.addTagsToPlaylist(id: destination.id, tagIDs: [first.id, first.id])
        #expect(try await order(store, destination) == ["D", "A", "B"])
        #expect(try await order(store, other) == ["A"])
        // Restoring through a tag retains live membership, and removing then
        // reapplying that tag proves the old exclusion was actually cleared.
        try await store.setTag(id: first.id, trackIDs: ["B"], present: false)
        #expect(try await order(store, destination) == ["D", "A"])
        try await store.setTag(id: first.id, trackIDs: ["B"], present: true)
        #expect(try await order(store, destination) == ["D", "A", "B"])
        #expect(try await order(store, other) == ["A"])
    }

    @Test func editingPlaylistRestoresOnlyNewOrExplicitlyReaddedTags() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A", "B"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B", "C"])
        let third = try await store.createTag(name: "Third", trackIDs: ["D"])
        let playlist = try await store.createPlaylist(name: "Edit", tagIDs: [first.id, third.id])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B", "D"])
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: [first.id, third.id], matchAll: false)
        #expect(try await order(store, playlist) == ["A"])

        let allTags = [first.id, second.id, third.id]
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: allTags, matchAll: false)
        #expect(try await order(store, playlist) == ["A", "B", "C"])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: allTags, matchAll: false, readdedTagIDs: [second.id])
        #expect(try await order(store, playlist) == ["A", "C", "B"])

        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: [first.id, third.id], matchAll: false, readdedTagIDs: [second.id])
        #expect(try await order(store, playlist) == ["A"])
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: allTags, matchAll: false)
        #expect(try await order(store, playlist) == ["A", "B", "C"])
    }

    @Test func directlyReaddingSongsDeletesTheirExclusionsAndPersists() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PlaylistReaddition-\(UUID().uuidString)/library.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Tag", trackIDs: ["A", "B", "C"])
        let playlist = try await store.createPlaylist(name: "Songs", tagIDs: [tag.id])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B", "C"])
        try await store.finishScan(root: "/music", generation: "initial", complete: true)
        #expect(try await order(store, playlist) == ["A"])
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["B", "B"])
        let database = try Database(url: url)
        #expect(try database.rows("SELECT track_id FROM playlist_exclusions WHERE playlist_id=?", [.text(playlist.id)]) { text($0, 0) } == ["C"])
        let reopened = try LibraryStore(url: url)
        #expect(try await order(reopened, playlist) == ["A", "B"])
    }

    @Test func tagDropPreservesMatchAllAndManualTracks() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A", "B"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B", "C"])
        let third = try await store.createTag(name: "Third", trackIDs: ["B", "D"])
        let playlist = try await store.createPlaylist(name: "All", tagIDs: [first.id], matchAll: true)
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["D"])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["A", "B"])

        try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [second.id])
        #expect(try await order(store, playlist) == ["D", "B"])
        try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [first.id])
        #expect(try await order(store, playlist) == ["D", "B"])
        try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [third.id])
        #expect(try await store.playlists().first?.tagIDs == [first.id, second.id, third.id].sorted())
        #expect(try await store.playlists().first?.matchAll == true)
        #expect(try await order(store, playlist) == ["D", "B"])
    }

    @Test func tagDropRejectsManualDeletedAndNoLongerTagPlaylists() async throws {
        let store = try store()
        try await seed(store)
        let tag = try await store.createTag(name: "Tag", trackIDs: ["A"])
        let manual = try await store.createPlaylist(name: "Manual")
        try await store.addToPlaylist(id: manual.id, trackIDs: ["C"])
        await #expect(throws: LibraryError.self) {
            try await store.addTagsToPlaylist(id: manual.id, tagIDs: [tag.id])
        }
        let changed = try await store.createPlaylist(name: "Changed", tagIDs: [tag.id])
        try await store.updatePlaylistTags(id: changed.id, tagIDs: [], matchAll: false)
        await #expect(throws: LibraryError.self) {
            try await store.addTagsToPlaylist(id: changed.id, tagIDs: [tag.id])
        }
        try await store.deletePlaylist(id: changed.id)
        await #expect(throws: LibraryError.self) {
            try await store.addTagsToPlaylist(id: changed.id, tagIDs: [tag.id])
        }
        #expect(try await store.playlists() == [manual])
        #expect(try await order(store, manual) == ["C"])
    }

    @Test func tagDropWithMissingTagRollsBackAllChanges() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B"])
        let playlist = try await store.createPlaylist(name: "Tags", tagIDs: [first.id])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["A"])
        do {
            try await store.addTagsToPlaylist(id: playlist.id, tagIDs: [first.id, second.id, "missing"])
            Issue.record("A missing tag must reject the entire drop")
        } catch { }
        #expect(try await store.playlists() == [playlist])
        #expect(try await order(store, playlist).isEmpty)
        try await store.setTag(id: first.id, trackIDs: ["A"], present: true)
        #expect(try await order(store, playlist).isEmpty)
    }

    @Test func matchAllAndCaseInsensitiveTags() async throws {
        let store = try store()
        try await seed(store)
        let first = try await store.createTag(name: "Focus")
        let duplicate = try await store.createTag(name: "#FOCUS")
        #expect(first.id == duplicate.id)
        let second = try await store.createTag(name: "Calm")
        try await store.setTag(id: first.id, trackIDs: ["A","B"], present: true)
        try await store.setTag(id: second.id, trackIDs: ["B","C"], present: true)
        let playlist = try await store.createPlaylist(name: "Both", tagIDs: [first.id,second.id], matchAll: true)
        #expect(try await order(store, playlist) == ["B"])
        try await store.updatePlaylistTags(id: playlist.id, tagIDs: [first.id,second.id], matchAll: false)
        #expect(try await order(store, playlist) == ["B","A","C"])
    }

    @Test func incompleteScanDoesNotRemoveTracks() async throws {
        let store = try store()
        try await seed(store)
        try await store.markSeen(["A"], generation: "partial")
        try await store.finishScan(root: "/music", generation: "partial", complete: false)
        #expect(try await store.trackCount() == 4)
        try await store.finishScan(root: "/music", generation: "partial", complete: true)
        #expect(try await store.trackCount() == 1)
        #expect(try await store.track(id: "B")?.isAvailable == false)
    }

    @Test func switchingRootHidesOldFilesOnlyAfterSuccessfulScan() async throws {
        let store = try store()
        try await seed(store)
        try await store.finishScan(root: "/other", generation: "failed", complete: false)
        #expect(try await store.trackCount() == 4)
        let newTrack = ScannedTrack(track: Track(id: "E", path: "/other/e.m4a", title: "E"), fingerprint: FileFingerprint(path: "/other/e.m4a", fileIdentity: "E", size: 100, modified: 1))
        try await store.importBatch([newTrack], root: "/other", generation: "new")
        try await store.finishScan(root: "/other", generation: "new", complete: true)
        #expect(try await store.trackIDs() == ["E"])
        #expect(try await store.track(id: "A")?.isAvailable == false)
    }

    @Test func renamePreservesTagsAndManualPlaylistMembership() async throws {
        let store = try store()
        try await seed(store)
        let tag = try await store.createTag(name: "Keep")
        try await store.setTag(id: tag.id, trackIDs: ["A"], present: true)
        let playlist = try await store.createPlaylist(name: "Manual")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["A"])
        let renamed = ScannedTrack(track: Track(id: "A", path: "/music/renamed.mp3", title: "New title"), fingerprint: FileFingerprint(path: "/music/renamed.mp3", fileIdentity: "A", size: 100, modified: 1))
        try await store.importBatch([renamed], root: "/music", generation: "renamed")
        #expect(try await store.tags(for: "A") == [tag])
        #expect(try await order(store, playlist) == ["A"])
        #expect(try await store.track(id: "A")?.path == "/music/renamed.mp3")
    }

    @Test func pagingSearchAndReorderValidation() async throws {
        let store = try store()
        try await seed(store)
        let page = try await store.queryTracks(offset: 1, limit: 2)
        #expect(page.map(\.id) == ["B","C"])
        #expect(try await store.trackCount(query: LibraryQuery(search: "%")) == 0)
        #expect(try await store.trackCount(query: LibraryQuery(search: "a")) == 1)
        let playlist = try await store.createPlaylist(name: "Manual")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["A","B"])
        do {
            try await store.reorderPlaylist(id: playlist.id, orderedIDs: ["B"])
            Issue.record("Incomplete reorder should have failed")
        } catch { }
        #expect(try await order(store, playlist) == ["A","B"])
    }

    @Test func queueSnapshotIncludesTracksBeyondTablePageLimit() async throws {
        let store = try store()
        let ids = (0..<1_205).map { String(format: "%04d", $0) }
        try await seed(store, ids: ids)
        let page = try await store.queryTracks(limit: 2_000)
        let queue = try await store.queueTracks()
        #expect(page.count == 1_000)
        #expect(queue.map(\.id) == ids)
    }

    @Test func batchReadsPreserveOrderAndCountDistinctTracksAcrossChunks() async throws {
        let store = try store()
        let ids = (0..<1_205).map { String(format: "%04d", $0) }
        try await seed(store, ids: ids)
        let tag = try await store.createTag(name: "Selected")
        try await store.setTag(id: tag.id, trackIDs: ids, present: true)
        let requested = Array(ids.reversed()) + [ids[0], "missing"]
        #expect(try await store.tracks(ids: requested).map(\.id) == Array(ids.reversed()) + [ids[0]])
        #expect(try await store.tracks(ids: []).isEmpty)
        #expect(try await store.tagCounts(trackIDs: requested) == [tag.id: ids.count])
        #expect(try await store.tagCounts(trackIDs: []).isEmpty)
    }

    @Test func failedBatchRollsBackAndCachedStatementsCanBeReused() async throws {
        let store = try store()
        try await seed(store)
        let playlist = try await store.createPlaylist(name: "Atomic")
        do {
            try await store.addToPlaylist(id: playlist.id, trackIDs: ["A", "missing"])
            Issue.record("A missing track should fail the whole playlist update")
        } catch { }
        #expect(try await order(store, playlist).isEmpty)
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["B", "C"])
        #expect(try await order(store, playlist) == ["B", "C"])
        try await store.removeFromPlaylist(id: playlist.id, trackIDs: ["B"])
        #expect(try await order(store, playlist) == ["C"])
    }

    @Test func playlistListIncludesSortedRulesAndEmptyPlaylists() async throws {
        let store = try store()
        let first = try await store.createTag(name: "First")
        let second = try await store.createTag(name: "Second")
        let empty = try await store.createPlaylist(name: "A")
        let rules = try await store.createPlaylist(name: "B", tagIDs: [second.id, first.id, second.id], matchAll: true)
        #expect(try await store.playlists() == [empty, rules])
    }


    @Test func timeLabelsHandleInvalidAndExtremeDurations() {
        #expect(timeLabel(-1) == "0:00")
        #expect(timeLabel(.nan) == "0:00")
        #expect(timeLabel(.infinity) == "0:00")
        #expect(timeLabel(65.9) == "1:05")
        #expect(!timeLabel(.greatestFiniteMagnitude).isEmpty)
    }

}
