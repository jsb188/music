import Foundation
import CSQLite

/// Every schema transition is transactional. Never silently downgrade a database
/// created by a newer app, or erase playlists/tags while rebuilding track storage.
enum LibrarySchema {
    static let version = 3

    static func migrate(_ db: Database) throws {
        let current = try readVersion(db)
        guard current <= version else { throw LibraryError("This library was created by a newer version of Music.") }
        if current == 0 {
            try db.transaction {
                // Another process may have upgraded while this connection waited
                // for SQLite's write lock. Never replay an old schema transition.
                let lockedVersion = try readVersion(db)
                guard lockedVersion <= version else { throw LibraryError("This library was created by a newer version of Music.") }
                if lockedVersion == 0 { for sql in version1 { try db.execute(sql) } }
            }
        }
        if current < 2 {
            db.clearStatements()
            // SQLite requires foreign keys disabled outside the table-rebuild
            // transaction. Their contents are preserved and checked before commit.
            try db.execute("PRAGMA foreign_keys=OFF")
            do {
                try db.transaction {
                    let lockedVersion = try readVersion(db)
                    guard lockedVersion <= version else { throw LibraryError("This library was created by a newer version of Music.") }
                    guard lockedVersion < 2 else { return }
                    try db.execute("CREATE TABLE tracks_v2 (added_order INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,root TEXT NOT NULL,path TEXT NOT NULL,title TEXT NOT NULL,artist TEXT NOT NULL DEFAULT '',album TEXT NOT NULL DEFAULT '',album_artist TEXT NOT NULL DEFAULT '',track_number INTEGER NOT NULL DEFAULT 0,track_total INTEGER NOT NULL DEFAULT 0,disc_number INTEGER NOT NULL DEFAULT 0,disc_total INTEGER NOT NULL DEFAULT 0,duration REAL NOT NULL DEFAULT 0,available INTEGER NOT NULL DEFAULT 1,identity TEXT NOT NULL,size INTEGER NOT NULL,modified REAL NOT NULL,seen TEXT NOT NULL,added_at REAL)")
                    try db.execute("INSERT INTO tracks_v2(added_order,id,root,path,title,artist,album,album_artist,track_number,track_total,disc_number,disc_total,duration,available,identity,size,modified,seen) SELECT rowid,id,root,path,title,artist,album,album_artist,track_number,track_total,disc_number,disc_total,duration,available,identity,size,modified,seen FROM tracks ORDER BY rowid")
                    try db.execute("DROP TABLE tracks")
                    try db.execute("ALTER TABLE tracks_v2 RENAME TO tracks")
                    for sql in version2Indexes { try db.execute(sql) }
                    let violations = try db.rows("PRAGMA foreign_key_check") { _ in true }
                    guard violations.isEmpty else { throw LibraryError("Library migration failed its relationship integrity check.") }
                    try db.execute("PRAGMA user_version=2")
                }
            } catch {
                db.clearStatements()
                try? db.execute("PRAGMA foreign_keys=ON")
                throw error
            }
            db.clearStatements()
            try db.execute("PRAGMA foreign_keys=ON")
        }
        if current < 3 {
            db.clearStatements()
            defer { db.clearStatements() }
            try db.transaction {
                let lockedVersion = try readVersion(db)
                guard lockedVersion <= version else { throw LibraryError("This library was created by a newer version of Music.") }
                guard lockedVersion < 3 else { return }
                try db.execute("ALTER TABLE tags ADD COLUMN sidebar_position INTEGER NOT NULL DEFAULT 0")
                try db.execute("ALTER TABLE playlists ADD COLUMN sidebar_position INTEGER NOT NULL DEFAULT 0")
                // Preserve the previous display order once, then let users keep
                // their own order independently of names and track positions.
                try db.execute("WITH ordered AS (SELECT id,ROW_NUMBER() OVER(ORDER BY name_key,id)-1 AS position FROM tags) UPDATE tags SET sidebar_position=(SELECT position FROM ordered WHERE ordered.id=tags.id)")
                try db.execute("WITH ordered AS (SELECT id,ROW_NUMBER() OVER(ORDER BY name COLLATE NOCASE,id)-1 AS position FROM playlists) UPDATE playlists SET sidebar_position=(SELECT position FROM ordered WHERE ordered.id=playlists.id)")
                try db.execute("CREATE INDEX tags_sidebar_order ON tags(sidebar_position,id)")
                try db.execute("CREATE INDEX playlists_sidebar_order ON playlists(sidebar_position,id)")
                try db.execute("PRAGMA user_version=3")
            }
        }
    }

    private static func readVersion(_ db: Database) throws -> Int {
        try db.rows("PRAGMA user_version") { Int(sqlite3_column_int($0, 0)) }.first ?? 0
    }

    private static let version2Indexes = [
        "CREATE UNIQUE INDEX tracks_active_path ON tracks(root,path) WHERE available=1",
        "CREATE INDEX tracks_title ON tracks(title COLLATE NOCASE,id)",
        "CREATE INDEX tracks_artist ON tracks(artist COLLATE NOCASE,album COLLATE NOCASE,disc_number,track_number,id)",
        "CREATE INDEX tracks_album ON tracks(album COLLATE NOCASE,album_artist COLLATE NOCASE,disc_number,track_number,id)",
        "CREATE INDEX tracks_identity ON tracks(root,identity)",
        "CREATE INDEX tracks_duration ON tracks(duration,id)"
    ]

    private static let version1 = [
        "CREATE TABLE IF NOT EXISTS tracks (id TEXT PRIMARY KEY,root TEXT NOT NULL,path TEXT NOT NULL,title TEXT NOT NULL,artist TEXT NOT NULL DEFAULT '',album TEXT NOT NULL DEFAULT '',album_artist TEXT NOT NULL DEFAULT '',track_number INTEGER NOT NULL DEFAULT 0,track_total INTEGER NOT NULL DEFAULT 0,disc_number INTEGER NOT NULL DEFAULT 0,disc_total INTEGER NOT NULL DEFAULT 0,duration REAL NOT NULL DEFAULT 0,available INTEGER NOT NULL DEFAULT 1,identity TEXT NOT NULL,size INTEGER NOT NULL,modified REAL NOT NULL,seen TEXT NOT NULL,UNIQUE(root,path))",
        "CREATE INDEX IF NOT EXISTS tracks_title ON tracks(title COLLATE NOCASE,id)",
        "CREATE INDEX IF NOT EXISTS tracks_artist ON tracks(artist COLLATE NOCASE,album COLLATE NOCASE,track_number,id)",
        "CREATE INDEX IF NOT EXISTS tracks_album ON tracks(album COLLATE NOCASE,disc_number,track_number,id)",
        "CREATE INDEX IF NOT EXISTS tracks_identity ON tracks(root,identity)",
        "CREATE TABLE IF NOT EXISTS tags (id TEXT PRIMARY KEY,name TEXT NOT NULL,name_key TEXT NOT NULL UNIQUE)",
        "CREATE TABLE IF NOT EXISTS track_tags (track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,PRIMARY KEY(track_id,tag_id))",
        "CREATE INDEX IF NOT EXISTS track_tags_tag ON track_tags(tag_id,track_id)",
        "CREATE TABLE IF NOT EXISTS playlists (id TEXT PRIMARY KEY,name TEXT NOT NULL,match_all INTEGER NOT NULL DEFAULT 0)",
        "CREATE TABLE IF NOT EXISTS playlist_tags (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,PRIMARY KEY(playlist_id,tag_id))",
        "CREATE TABLE IF NOT EXISTS playlist_entries (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,position INTEGER NOT NULL,manual INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(playlist_id,track_id))",
        "CREATE INDEX IF NOT EXISTS playlist_order ON playlist_entries(playlist_id,position)",
        "CREATE TABLE IF NOT EXISTS playlist_exclusions (playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,PRIMARY KEY(playlist_id,track_id))",
        "PRAGMA user_version=1"
    ]

}
