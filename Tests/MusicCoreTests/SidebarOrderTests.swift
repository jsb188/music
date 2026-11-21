import Foundation
import Testing
@testable import MusicCore

struct SidebarOrderTests {
    private func seed(_ store: LibraryStore) async throws {
        let tracks = ["A", "B"].map { id in
            ScannedTrack(track: Track(id: id, path: "/music/\(id).m4a", title: id),
                         fingerprint: FileFingerprint(path: "/music/\(id).m4a", fileIdentity: id, size: 1, modified: 1))
        }
        try await store.importBatch(tracks, root: "/music", generation: "seed")
    }

    @Test func ordersPersistAcrossRenameCreationAndReopeningWithoutChangingSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSidebarOrder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try LibraryStore(url: url)
        try await seed(store)
        let zebra = try await store.createTag(name: "Zebra", trackIDs: ["A", "B"])
        let alpha = try await store.createTag(name: "Alpha", trackIDs: ["A"])
        let middle = try await store.createTag(name: "Middle", trackIDs: ["B"])
        let rules = try await store.createPlaylist(name: "Zebra", tagIDs: [zebra.id])
        let manual = try await store.createPlaylist(name: "Alpha")
        let empty = try await store.createPlaylist(name: "Middle")
        try await store.addToPlaylist(id: manual.id, trackIDs: ["B", "A"])
        #expect(try await store.tags().map(\.id) == [zebra.id, alpha.id, middle.id])
        #expect(try await store.playlists().map(\.id) == [rules.id, manual.id, empty.id])

        try await store.reorderTags(orderedIDs: [middle.id, zebra.id, alpha.id])
        try await store.reorderPlaylists(orderedIDs: [empty.id, manual.id, rules.id])
        try await store.renameTag(id: zebra.id, name: "AAA")
        try await store.renamePlaylist(id: empty.id, name: "ZZZ")
        let duplicate = try await store.createTag(name: "ALPHA", trackIDs: ["B"])
        #expect(duplicate.id == alpha.id)
        let appendedTag = try await store.createTag(name: "Aardvark", trackIDs: ["A"])
        let appendedPlaylist = try await store.createPlaylist(name: "Aardvark")
        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.tags().map(\.id) == [middle.id, zebra.id, alpha.id, appendedTag.id])
        #expect(try await reopened.tags(for: "A").map(\.id) == [zebra.id, alpha.id, appendedTag.id])
        #expect(try await reopened.playlists().map(\.id) == [empty.id, manual.id, rules.id, appendedPlaylist.id])
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: manual.id)) == ["B", "A"])
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: rules.id)) == ["A", "B"])
    }

    @Test func invalidAndStaleReordersLeaveBothCollectionsUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSidebarStale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A"])
        let second = try await store.createTag(name: "Second", trackIDs: ["B"])
        let firstPlaylist = try await store.createPlaylist(name: "First")
        let secondPlaylist = try await store.createPlaylist(name: "Second")
        for ids in [[first.id], [first.id, first.id], [first.id, "missing"]] {
            await #expect(throws: LibraryError.self) { try await store.reorderTags(orderedIDs: ids) }
        }
        for ids in [[firstPlaylist.id], [firstPlaylist.id, firstPlaylist.id], [firstPlaylist.id, "missing"]] {
            await #expect(throws: LibraryError.self) { try await store.reorderPlaylists(orderedIDs: ids) }
        }
        #expect(try await store.tags().map(\.id) == [first.id, second.id])
        #expect(try await store.playlists().map(\.id) == [firstPlaylist.id, secondPlaylist.id])
        let added = try await store.createTag(name: "Added", trackIDs: ["A"])
        let addedPlaylist = try await store.createPlaylist(name: "Added")
        await #expect(throws: LibraryError.self) { try await store.reorderTags(orderedIDs: [second.id, first.id]) }
        await #expect(throws: LibraryError.self) { try await store.reorderPlaylists(orderedIDs: [secondPlaylist.id, firstPlaylist.id]) }
        try await store.deleteTag(id: first.id)
        try await store.deletePlaylist(id: firstPlaylist.id)
        await #expect(throws: LibraryError.self) { try await store.reorderTags(orderedIDs: [added.id, second.id, first.id]) }
        await #expect(throws: LibraryError.self) { try await store.reorderPlaylists(orderedIDs: [addedPlaylist.id, secondPlaylist.id, firstPlaylist.id]) }
        #expect(try await store.tags().map(\.id) == [second.id, added.id])
        #expect(try await store.playlists().map(\.id) == [secondPlaylist.id, addedPlaylist.id])
        try await store.reorderTags(orderedIDs: [added.id, second.id])
        try await store.reorderPlaylists(orderedIDs: [addedPlaylist.id, secondPlaylist.id])
        #expect(try await store.tags().map(\.id) == [added.id, second.id])
        #expect(try await store.playlists().map(\.id) == [addedPlaylist.id, secondPlaylist.id])
    }

    @Test func failedReordersRollBackEarlierPositionWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSidebarAtomic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try LibraryStore(url: url)
        try await seed(store)
        let first = try await store.createTag(name: "First", trackIDs: ["A"])
        let blocked = try await store.createTag(name: "Blocked", trackIDs: ["A"])
        let last = try await store.createTag(name: "Last", trackIDs: ["A"])
        let firstPlaylist = try await store.createPlaylist(name: "First")
        let blockedPlaylist = try await store.createPlaylist(name: "Blocked")
        let lastPlaylist = try await store.createPlaylist(name: "Last")
        let db = try Database(url: url)
        try db.execute("CREATE TRIGGER reject_tag_order BEFORE UPDATE OF sidebar_position ON tags WHEN NEW.name='Blocked' BEGIN SELECT RAISE(ABORT,'Rejected'); END")
        try db.execute("CREATE TRIGGER reject_playlist_order BEFORE UPDATE OF sidebar_position ON playlists WHEN NEW.name='Blocked' BEGIN SELECT RAISE(ABORT,'Rejected'); END")
        await #expect(throws: LibraryError.self) { try await store.reorderTags(orderedIDs: [last.id, blocked.id, first.id]) }
        await #expect(throws: LibraryError.self) { try await store.reorderPlaylists(orderedIDs: [lastPlaylist.id, blockedPlaylist.id, firstPlaylist.id]) }
        #expect(try await store.tags().map(\.id) == [first.id, blocked.id, last.id])
        #expect(try await store.playlists().map(\.id) == [firstPlaylist.id, blockedPlaylist.id, lastPlaylist.id])
    }
}
