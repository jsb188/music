import Foundation
import Testing
@testable import MusicCore

struct TagLifecycleTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TagLifecycle-\(UUID().uuidString)/library.sqlite")
    }

    private func seed(_ store: LibraryStore) async throws {
        let tracks = ["A", "B", "C"].map { id in
            ScannedTrack(track: Track(id: id, path: "/music/\(id).mp3", title: id),
                         fingerprint: FileFingerprint(path: "/music/\(id).mp3", fileIdentity: id, size: 100, modified: 1))
        }
        try await store.importBatch(tracks, root: "/music", generation: "initial")
        try await store.finishScan(root: "/music", generation: "initial", complete: true)
    }

    @Test func removingLastMemberDeletesOnlyThatTag() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Focus", trackIDs: ["A", "B"])
        let other = try await store.createTag(name: "Other", trackIDs: ["C"])

        try await store.setTag(id: tag.id, trackIDs: ["A", "A"], present: false)
        #expect(try await store.tags().contains(tag))
        #expect(try await store.tags(for: "B") == [tag])
        try await store.setTag(id: tag.id, trackIDs: ["A"], present: false)
        #expect(try await store.tags().contains(tag))

        try await store.setTag(id: tag.id, trackIDs: ["B", "B"], present: false)
        #expect(try await store.tags() == [other])
        #expect(try await store.tags(for: "A").isEmpty)
        #expect(try await store.tags(for: "B").isEmpty)
        // A repeated removal from a deleted tag is harmless.
        try await store.setTag(id: tag.id, trackIDs: ["B"], present: false)
        #expect(try await store.tags() == [other])
    }

    @Test func deletionReconcilesRulesButPreservesManualPlaylistEntries() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Focus", trackIDs: ["A", "B"])
        let playlist = try await store.createPlaylist(name: "Mixed", tagIDs: [tag.id])
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["A", "C"])

        try await store.setTag(id: tag.id, trackIDs: ["A", "B"], present: false)
        #expect(try await store.tags().isEmpty)
        #expect(try await store.playlists().first?.tagIDs.isEmpty == true)
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id, sort: .playlist)) == ["A", "C"])
    }

    @Test func remainingMatchAllRulesAreReconciledAfterTagDeletion() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B"])
        let playlist = try await store.createPlaylist(name: "Both", tagIDs: [first.id, second.id], matchAll: true)
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["C"])

        try await store.setTag(id: first.id, trackIDs: ["A"], present: false)
        #expect(try await store.playlists().first?.tagIDs == [second.id])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id, sort: .playlist)) == ["C", "B"])
    }

    @Test func unavailableMembersKeepTheirTagsUntilExplicitlyRemoved() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Keep", trackIDs: ["A", "B"])
        try await store.markSeen(["A"], generation: "next")
        try await store.finishScan(root: "/music", generation: "next", complete: true)
        try await store.setTag(id: tag.id, trackIDs: ["A"], present: false)

        #expect(try await store.trackCount(query: LibraryQuery(tagID: tag.id)) == 0)
        #expect(try await store.tags() == [tag])
        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.tags(for: "B") == [tag])
        try await reopened.setTag(id: tag.id, trackIDs: ["B"], present: false)
        #expect(try await reopened.tags().isEmpty)
    }

    @Test func atomicCreationDeduplicatesAndRollsBackFailedAssignments() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        await #expect(throws: LibraryError.self) {
            _ = try await store.createTag(name: "Empty", trackIDs: [])
        }
        do {
            _ = try await store.createTag(name: "Failed", trackIDs: ["A", "missing"])
            Issue.record("Missing tracks must fail the atomic assignment")
        } catch { }
        #expect(try await store.tags().isEmpty)
        #expect(try await store.tags(for: "A").isEmpty)

        let tag = try await store.createTag(name: "Focus", trackIDs: ["A", "A"])
        do {
            _ = try await store.createTag(name: "FOCUS", trackIDs: ["B", "missing"])
            Issue.record("Failed assignments must not change an existing tag")
        } catch { }
        #expect(try await store.tags(for: "A") == [tag])
        #expect(try await store.tags(for: "B").isEmpty)
        let duplicate = try await store.createTag(name: "FOCUS", trackIDs: ["B"])
        #expect(duplicate == tag)
        #expect(try await store.tags(for: "B") == [tag])
    }

    @Test func creatingExistingTagAddsAllSelectedTracksAndUpdatesPlaylists() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let tag = try await store.createTag(name: "Quiet work", trackIDs: ["A"])
        let playlist = try await store.createPlaylist(name: "Work", tagIDs: [tag.id])

        for name in ["Quiet_work", "#QUIET-WORK!"] {
            let result = try await store.createTag(name: name, trackIDs: ["A", "B", "C", "B"])
            #expect(result == tag)
            #expect(try await store.tags() == [tag])
            #expect(try await store.tagCounts(trackIDs: ["A", "B", "C"]) == [tag.id: 3])
            #expect(try await store.trackIDs(query: LibraryQuery(tagID: tag.id)) == ["A", "B", "C"])
            #expect(Set(try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id))) == Set(["A", "B", "C"]))
        }
    }

    @Test func openingLibraryPrunesLegacyEmptyTagsAndRepairsPlaylists() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LibraryStore(url: url)
        try await seed(store)
        let empty = try await store.createTag(name: "Legacy empty")
        let populated = try await store.createTag(name: "Populated", trackIDs: ["A"])
        let orphanRule = try await store.createPlaylist(name: "Orphan rule", tagIDs: [empty.id])
        let mixedRule = try await store.createPlaylist(name: "Mixed rules", tagIDs: [empty.id, populated.id], matchAll: true)
        try await store.addToPlaylist(id: orphanRule.id, trackIDs: ["C"])
        try await store.addToPlaylist(id: mixedRule.id, trackIDs: ["C"])
        let database = try Database(url: url)
        try database.execute("INSERT INTO playlist_entries(playlist_id,track_id,position,manual) VALUES(?,?,1,0)", [.text(orphanRule.id), .text("B")])

        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.tags() == [populated])
        let playlists = try await reopened.playlists()
        #expect(playlists.first { $0.id == orphanRule.id }?.tagIDs.isEmpty == true)
        #expect(playlists.first { $0.id == mixedRule.id }?.tagIDs == [populated.id])
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: orphanRule.id, sort: .playlist)) == ["C"])
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: mixedRule.id, sort: .playlist)) == ["C", "A"])
        #expect(try database.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }
}
