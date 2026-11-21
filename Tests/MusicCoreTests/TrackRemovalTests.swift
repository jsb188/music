import Foundation
import Testing
@testable import MusicCore

struct TrackRemovalTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TrackRemoval-\(UUID().uuidString)/library.sqlite")
    }

    private func seed(_ store: LibraryStore) async throws {
        let tracks = ["A", "B", "C", "D"].map { id in
            ScannedTrack(track: Track(id: id, path: "/music/\(id).mp3", title: id),
                         fingerprint: FileFingerprint(path: "/music/\(id).mp3", fileIdentity: id, size: 100, modified: 1))
        }
        try await store.importBatch(tracks, root: "/music", generation: "initial")
    }

    @Test func selectedScanRecordsPreserveIdentityAndIncludeUnavailableTracks() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        try await store.markSeen(["B"], generation: "next")
        try await store.finishScan(root: "/music", generation: "next", complete: true)

        let records = try await store.scanRecords(ids: ["C", "missing", "B", "C"])
        #expect(records.map(\.trackID) == ["C", "B"])
        #expect(records.map(\.isAvailable) == [false, true])
        #expect(records.map(\.fingerprint.fileIdentity) == ["C", "B"])
        #expect(records.first?.fingerprint == FileFingerprint(path: "/music/C.mp3", fileIdentity: "C", size: 100, modified: 1))
        #expect(try await store.scanRecords(ids: []).isEmpty)
    }

    @Test func removalCascadesWithoutChangingRemainingMembershipOrOrder() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let deletedA = try await store.createTag(name: "Only A", trackIDs: ["A"])
        let shared = try await store.createTag(name: "Shared", trackIDs: ["A", "B"])
        let other = try await store.createTag(name: "Other", trackIDs: ["C", "D"])
        let deletedC = try await store.createTag(name: "Only C", trackIDs: ["C"])
        try await store.reorderTags(orderedIDs: [other.id, deletedA.id, shared.id, deletedC.id])
        let manual = try await store.createPlaylist(name: "Manual")
        try await store.addToPlaylist(id: manual.id, trackIDs: ["D", "A", "C", "B"])
        let rules = try await store.createPlaylist(name: "Rules", tagIDs: [shared.id])
        try await store.addToPlaylist(id: rules.id, trackIDs: ["D"])
        try await store.reorderPlaylist(id: rules.id, orderedIDs: ["D", "B", "A"])
        let exclusions = try await store.createPlaylist(name: "Exclusions", tagIDs: [shared.id])
        try await store.removeFromPlaylist(id: exclusions.id, trackIDs: ["A", "C", "D"])
        try await store.reorderPlaylists(orderedIDs: [rules.id, exclusions.id, manual.id])

        try await store.removeTracks(ids: ["A", "C", "A", "missing"])

        #expect(try await store.track(id: "A") == nil)
        #expect(try await store.track(id: "C") == nil)
        #expect(try await store.trackIDs() == ["B", "D"])
        #expect(try await store.tags() == [other, shared])
        #expect(try await store.tags(for: "B") == [shared])
        #expect(try await store.tags(for: "D") == [other])
        #expect(try await store.playlists().map(\.id) == [rules.id, exclusions.id, manual.id])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: manual.id, sort: .playlist)) == ["D", "B"])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: rules.id, sort: .playlist)) == ["D", "B"])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: exclusions.id, sort: .playlist)) == ["B"])
        let database = try Database(url: url)
        #expect(try database.rows("SELECT track_id FROM playlist_exclusions WHERE playlist_id=?", [.text(exclusions.id)]) { text($0, 0) } == ["D"])
        #expect(try database.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)

        // Retrying a partial Trash operation, including an empty success list,
        // never removes additional tracks or changes surviving positions.
        try await store.removeTracks(ids: ["A", "C"])
        try await store.removeTracks(ids: [])
        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.trackIDs() == ["B", "D"])
        #expect(try await reopened.tags() == [other, shared])
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: manual.id, sort: .playlist)) == ["D", "B"])
    }

    @Test func pruningTagsReconcilesRemainingRulesAndRespectsExclusions() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let deleted = try await store.createTag(name: "Deleted", trackIDs: ["A"])
        let remaining = try await store.createTag(name: "Remaining", trackIDs: ["B", "C"])
        let matchAll = try await store.createPlaylist(name: "Both", tagIDs: [deleted.id, remaining.id], matchAll: true)
        try await store.addToPlaylist(id: matchAll.id, trackIDs: ["D"])
        try await store.removeFromPlaylist(id: matchAll.id, trackIDs: ["C"])
        let lastRule = try await store.createPlaylist(name: "Last rule", tagIDs: [deleted.id])
        try await store.addToPlaylist(id: lastRule.id, trackIDs: ["D"])

        try await store.removeTracks(ids: ["A"])

        let playlists = try await store.playlists()
        #expect(try await store.tags() == [remaining])
        #expect(playlists.first { $0.id == matchAll.id }?.tagIDs == [remaining.id])
        #expect(playlists.first { $0.id == lastRule.id }?.tagIDs.isEmpty == true)
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: matchAll.id, sort: .playlist)) == ["D", "B"])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: lastRule.id, sort: .playlist)) == ["D"])
    }

    @Test func cleanupFailureRollsBackTrackAndRelationshipDeletion() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Protected", trackIDs: ["A"])
        let playlist = try await store.createPlaylist(name: "Mixed", tagIDs: [tag.id])
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["B"])
        let database = try Database(url: url)
        try database.execute("CREATE TRIGGER reject_tag_cleanup BEFORE DELETE ON tags WHEN OLD.name='Protected' BEGIN SELECT RAISE(ABORT,'Rejected'); END")

        await #expect(throws: LibraryError.self) {
            try await store.removeTracks(ids: ["A", "C"])
        }

        #expect(try await store.trackIDs() == ["A", "B", "C", "D"])
        #expect(try await store.tags(for: "A") == [tag])
        #expect(try await store.playlists().first?.tagIDs == [tag.id])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id, sort: .playlist)) == ["A", "B"])
        #expect(try database.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }
}
