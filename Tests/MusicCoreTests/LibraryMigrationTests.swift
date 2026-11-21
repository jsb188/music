import Foundation
import Testing
import CSQLite
@testable import MusicCore

struct LibraryMigrationTests {
    private func legacyDatabase(at url: URL) throws {
        let db = try Database(url: url)
        let statements = [
            "CREATE TABLE tracks (id TEXT PRIMARY KEY,root TEXT NOT NULL,path TEXT NOT NULL,title TEXT NOT NULL,artist TEXT NOT NULL DEFAULT '',album TEXT NOT NULL DEFAULT '',album_artist TEXT NOT NULL DEFAULT '',track_number INTEGER NOT NULL DEFAULT 0,track_total INTEGER NOT NULL DEFAULT 0,disc_number INTEGER NOT NULL DEFAULT 0,disc_total INTEGER NOT NULL DEFAULT 0,duration REAL NOT NULL DEFAULT 0,available INTEGER NOT NULL DEFAULT 1,identity TEXT NOT NULL,size INTEGER NOT NULL,modified REAL NOT NULL,seen TEXT NOT NULL,UNIQUE(root,path))",
            "CREATE TABLE tags (id TEXT PRIMARY KEY,name TEXT NOT NULL,name_key TEXT NOT NULL UNIQUE)",
            "CREATE TABLE track_tags (track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,PRIMARY KEY(track_id,tag_id))",
            "CREATE TABLE playlists (id TEXT PRIMARY KEY,name TEXT NOT NULL,match_all INTEGER NOT NULL DEFAULT 0)",
            "CREATE TABLE playlist_tags (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,PRIMARY KEY(playlist_id,tag_id))",
            "CREATE TABLE playlist_entries (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,position INTEGER NOT NULL,manual INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(playlist_id,track_id))",
            "CREATE TABLE playlist_exclusions (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,PRIMARY KEY(playlist_id,track_id))",
            "INSERT INTO tracks(id,root,path,title,identity,size,modified,seen) VALUES('B','/music','/music/B.m4a','B','B',100,1,'old'),('A','/music','/music/A.m4a','A','A',100,1,'old')",
            "INSERT INTO tags VALUES('tag','Keep','keep')",
            "INSERT INTO track_tags VALUES('B','tag')",
            "INSERT INTO playlists VALUES('playlist','Keep',0)",
            "INSERT INTO playlist_tags VALUES('playlist','tag')",
            "INSERT INTO playlist_entries VALUES('playlist','A',0,1)",
            "INSERT INTO playlist_exclusions VALUES('playlist','B')",
            "PRAGMA user_version=1"
        ]
        for statement in statements { try db.execute(statement) }
    }

    @Test func migratesLegacyOrderAndRelationshipsWithoutInventingDates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMigration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try legacyDatabase(at: url)
        let store = try LibraryStore(url: url)
        let recent = LibraryQuery(sort: .added, ascending: false)
        #expect(try await store.trackIDs(query: recent) == ["A", "B"])
        #expect(try await store.track(id: "A")?.addedAt == nil)
        #expect(try await store.tags(for: "B").map(\.id) == ["tag"])
        #expect(try await store.playlists().first?.tagIDs == ["tag"])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: "playlist")) == ["A"])
        let track = Track(id: "C", path: "/music/C.m4a", title: "C")
        let item = ScannedTrack(track: track, fingerprint: FileFingerprint(path: track.path, fileIdentity: "C", size: 100, modified: 1))
        try await store.importBatch([item], root: "/music", generation: "new")
        let added = try #require(try await store.track(id: "C")?.addedAt)
        try await store.importBatch([item], root: "/music", generation: "again")
        #expect(try await store.track(id: "C")?.addedAt == added)
        #expect(try await store.trackIDs(query: recent) == ["C", "A", "B"])
        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.trackIDs(query: recent) == ["C", "A", "B"])
        try await reopened.restoreExcludedTracks(playlistID: "playlist")
        #expect(try await reopened.trackIDs(query: LibraryQuery(playlistID: "playlist", sort: .playlist)) == ["A", "B"])
        let db = try Database(url: url)
        #expect(try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [Int32(LibrarySchema.version)])
        #expect(try db.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }

    @Test func sidebarMigrationPreservesExistingAlphabeticalOrderAndRelationships() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSidebarMigration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try legacyDatabase(at: url)
        let db = try Database(url: url)
        try db.execute("INSERT INTO tags VALUES('z','Zebra','zebra'),('a','alpha','alpha')")
        try db.execute("INSERT INTO track_tags VALUES('A','z'),('A','a')")
        try db.execute("INSERT INTO playlists VALUES('z','Zebra',0),('a','alpha',0)")
        let store = try LibraryStore(url: url)
        #expect(try await store.tags().map(\.id) == ["a", "tag", "z"])
        #expect(try await store.tags(for: "A").map(\.id) == ["a", "z"])
        #expect(try await store.playlists().map(\.id) == ["a", "playlist", "z"])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: "playlist")) == ["A"])
        #expect(try await store.playlists().first(where: { $0.id == "playlist" })?.tagIDs == ["tag"])
        #expect(try db.rows("SELECT sidebar_position FROM tags ORDER BY sidebar_position") { sqlite3_column_int($0, 0) } == [0, 1, 2])
        #expect(try db.rows("SELECT sidebar_position FROM playlists ORDER BY sidebar_position") { sqlite3_column_int($0, 0) } == [0, 1, 2])
        #expect(try db.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }

    @Test func versionTwoSidebarMigrationIsAtomicAndDoesNotReplay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSidebarVersionTwo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try Database(url: directory.appendingPathComponent("library.sqlite"))
        // Version 3 only changes these two collections. The unrelated track
        // schema is deliberately absent from this focused migration fixture.
        try db.execute("CREATE TABLE tags(id TEXT PRIMARY KEY,name TEXT NOT NULL,name_key TEXT NOT NULL UNIQUE)")
        try db.execute("CREATE TABLE playlists(id TEXT PRIMARY KEY,name TEXT NOT NULL,match_all INTEGER NOT NULL DEFAULT 0)")
        try db.execute("INSERT INTO tags VALUES('z','Zebra','zebra'),('a','alpha','alpha')")
        try db.execute("INSERT INTO playlists VALUES('z','Zebra',0),('a','alpha',0)")
        try db.execute("PRAGMA user_version=2")
        // A conflicting index fails after both ALTER TABLE statements. Neither
        // new column nor the version marker may survive the rollback.
        try db.execute("CREATE INDEX tags_sidebar_order ON tags(name_key)")
        #expect(throws: LibraryError.self) { try LibrarySchema.migrate(db) }
        #expect(try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [2])
        #expect(try db.rows("SELECT name FROM pragma_table_info('tags') WHERE name='sidebar_position'") { _ in true }.isEmpty)
        #expect(try db.rows("SELECT name FROM pragma_table_info('playlists') WHERE name='sidebar_position'") { _ in true }.isEmpty)
        try db.execute("DROP INDEX tags_sidebar_order")
        try LibrarySchema.migrate(db)
        #expect(try db.rows("SELECT id FROM tags ORDER BY sidebar_position") { text($0, 0) } == ["a", "z"])
        #expect(try db.rows("SELECT id FROM playlists ORDER BY sidebar_position") { text($0, 0) } == ["a", "z"])
        try db.execute("UPDATE tags SET sidebar_position=CASE id WHEN 'z' THEN 0 ELSE 1 END")
        try LibrarySchema.migrate(db)
        #expect(try db.rows("SELECT id FROM tags ORDER BY sidebar_position") { text($0, 0) } == ["z", "a"])
    }

    @Test func failedMigrationRollsBackAndFutureVersionsAreRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMigrationFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try legacyDatabase(at: url)
        let db = try Database(url: url)
        try db.execute("PRAGMA foreign_keys=OFF")
        try db.execute("INSERT INTO track_tags VALUES('missing','tag')")
        #expect(throws: LibraryError.self) { _ = try LibraryStore(url: url) }
        #expect(try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [1])
        #expect(try db.rows("SELECT name FROM pragma_table_info('tracks') WHERE name='added_at'") { _ in true }.isEmpty)
        try db.execute("PRAGMA user_version=99")
        #expect(throws: LibraryError.self) { _ = try LibraryStore(url: url) }
        #expect(try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [99])
    }

    @Test func failedScanCommitRollsBackPathReleasesAndEarlierInserts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicAtomicScan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        func item(_ id: String, _ path: String) -> ScannedTrack {
            ScannedTrack(track: Track(id: id, path: path, title: id), fingerprint: FileFingerprint(path: path, fileIdentity: id, size: 1, modified: 1))
        }
        try await store.importBatch([item("old", "/music/A.m4a")], root: "/music", generation: "initial")
        do {
            try await store.commitScan(root: "/music", imports: [item("new1", "/music/A.m4a"), item("new2", "/music/A.m4a")], seenIDs: [], removedIDs: ["old"], full: true)
            Issue.record("Conflicting active paths must fail the entire commit")
        } catch { }
        #expect(try await store.trackIDs() == ["old"])
        #expect(try await store.track(id: "new1") == nil)
    }

    @Test func concurrentOpenersApplyLegacyMigrationOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicConcurrentMigration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try legacyDatabase(at: url)
        try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let store = try LibraryStore(url: url)
                    return try await store.trackIDs(query: LibraryQuery(sort: .added, ascending: false))
                }
            }
            for try await ids in group { #expect(ids == ["A", "B"]) }
        }
        let reopened = try LibraryStore(url: url)
        #expect(try await reopened.tags(for: "B").map(\.id) == ["tag"])
        let db = try Database(url: url)
        #expect(try db.rows("PRAGMA foreign_key_check") { _ in true }.isEmpty)
        #expect(try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) } == [Int32(LibrarySchema.version)])
    }

}
