import Foundation
import CSQLite

public struct LibraryError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

public struct FileFingerprint: Sendable, Equatable {
    public var path: String
    public var fileIdentity: String
    public var size: Int64
    public var modified: Double
    public init(path: String, fileIdentity: String, size: Int64, modified: Double) {
        self.path = path; self.fileIdentity = fileIdentity; self.size = size; self.modified = modified
    }
}

public struct ScanRecord: Sendable {
    public var trackID: String
    public var fingerprint: FileFingerprint
    public var isAvailable: Bool
}

public struct ScannedTrack: Sendable {
    public var track: Track
    public var fingerprint: FileFingerprint
    public init(track: Track, fingerprint: FileFingerprint) { self.track = track; self.fingerprint = fingerprint }
}

/// All SQLite work is serialized here, independently of the main actor.
public actor LibraryStore {
    private let db: Database
    private static let columns = "t.id,t.path,t.title,t.artist,t.album,t.album_artist,t.track_number,t.track_total,t.disc_number,t.disc_total,t.duration,t.available,t.added_at"

    public init(url: URL) throws {
        let database = try Database(url: url)
        try LibrarySchema.migrate(database)
        try database.transaction {
            let hasEmptyTags = try database.rows("SELECT 1 FROM tags WHERE NOT EXISTS(SELECT 1 FROM track_tags WHERE tag_id=tags.id) LIMIT 1") { _ in true }.first ?? false
            if hasEmptyTags {
                try database.execute("DELETE FROM tags WHERE NOT EXISTS(SELECT 1 FROM track_tags WHERE tag_id=tags.id)")
                try Self.reconcilePlaylists(database)
            }
        }
        db = database
    }


    private static func decodeTrack(_ row: OpaquePointer) -> Track {
        Track(id: text(row, 0), path: text(row, 1), title: text(row, 2), artist: text(row, 3), album: text(row, 4), albumArtist: text(row, 5), trackNumber: Int(sqlite3_column_int(row, 6)), trackTotal: Int(sqlite3_column_int(row, 7)), discNumber: Int(sqlite3_column_int(row, 8)), discTotal: Int(sqlite3_column_int(row, 9)), duration: sqlite3_column_double(row, 10), isAvailable: sqlite3_column_int(row, 11) != 0, addedAt: sqlite3_column_type(row, 12) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(row, 12)))
    }

    private func selection(_ query: LibraryQuery, includeSearch: Bool = true) -> (String, [SQLValue]) {
        var conditions = [String](), values = [SQLValue]()
        if let playlistID = query.playlistID {
            conditions.append("EXISTS(SELECT 1 FROM playlist_entries p WHERE p.track_id=t.id AND p.playlist_id=?)")
            values.append(.text(playlistID))
        }
        if query.playlistID == nil || query.mostPlayedIDs != nil { conditions.append("t.available=1") }
        if let tagID = query.tagID {
            conditions.append("EXISTS(SELECT 1 FROM track_tags tt WHERE tt.track_id=t.id AND tt.tag_id=?)")
            values.append(.text(tagID))
        }
        if includeSearch {
            let (sql, searchValues) = searchSelection(query)
            if sql != "1" { conditions.append(sql) }
            values.append(contentsOf: searchValues)
        }
        return (conditions.joined(separator: " AND "), values)
    }

    private func searchSelection(_ query: LibraryQuery) -> (String, [SQLValue]) {
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return ("1", []) }
        let columns: [String]
        switch query.searchScope {
        case .all: columns = ["t.title", "t.artist", "t.album"]
        case .title: columns = ["t.title"]
        case .album: columns = ["t.album"]
        case .artist: columns = ["t.artist"]
        }
        var sql = "(" + columns.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")"
        if search.lowercased() == "unknown album", query.searchScope == .all || query.searchScope == .album {
            // Match the display label used for missing album metadata as well.
            sql = "(" + sql + " OR TRIM(COALESCE(t.album, ''), char(9,10,13,32)) = '')"
        }
        let escaped = search.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return (sql, Array(repeating: .text("%\(escaped)%"), count: columns.count))
    }

    private func positionOrdering(_ query: LibraryQuery, ascending: Bool, rankColumn: String = "CAST(played.key AS INTEGER)") -> (String, [SQLValue]) {
        let direction = ascending ? "ASC" : "DESC"
        if let playlistID = query.playlistID {
            return ("(SELECT position FROM playlist_entries p WHERE p.track_id=t.id AND p.playlist_id=?) \(direction),t.id \(direction)", [.text(playlistID)])
        }
        if query.mostPlayedIDs != nil { return ("\(rankColumn) \(direction)", []) }
        if query.isRecentlyAdded { return ("t.added_order \(ascending ? "DESC" : "ASC")", []) }
        return ("t.title COLLATE NOCASE \(direction),t.id \(direction)", [])
    }

    private func ordering(_ query: LibraryQuery, rankColumn: String = "CAST(played.key AS INTEGER)", positionColumn: String? = nil) -> (String, [SQLValue]) {
        let direction = query.ascending ? "ASC" : "DESC"
        switch query.sort {
        case .title: return ("t.title COLLATE NOCASE \(direction),t.id", [])
        case .artist: return ("t.artist COLLATE NOCASE \(direction),t.album COLLATE NOCASE,t.disc_number,t.track_number,t.id", [])
        case .album: return ("t.album COLLATE NOCASE \(direction),t.disc_number,t.track_number,t.id", [])
        case .duration: return ("t.duration \(direction),t.id", [])
        // Historical rows retain an explicit insertion order; new rows also record a date.
        case .added: return ("t.added_order \(direction)", [])
        case .mostPlayed:
            guard query.mostPlayedIDs != nil else { return ("t.title COLLATE NOCASE,t.id", []) }
            // The ranked list starts with the greatest total. Descending popularity
            // therefore traverses its zero-based JSON index in ascending order.
            return ("\(rankColumn) \(query.ascending ? "DESC" : "ASC")", [])
        case .playlist:
            guard let id = query.playlistID else { return ("t.title COLLATE NOCASE,t.id", []) }
            return ("(SELECT position FROM playlist_entries p WHERE p.track_id=t.id AND p.playlist_id=?) \(direction),t.id", [.text(id)])
        case .position:
            if let positionColumn { return ("\(positionColumn) \(direction)", []) }
            return positionOrdering(query, ascending: query.ascending, rankColumn: rankColumn)
        }
    }

    private func source(_ query: LibraryQuery) throws -> (String, [SQLValue]) {
        // A newer search/scope can supersede a read while it waits for this actor.
        // Discard it before encoding ranking IDs or scanning/sorting library rows.
        try Task.checkCancellation()
        guard let ids = query.mostPlayedIDs else { return ("tracks t", []) }
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        let json = String(decoding: try JSONEncoder().encode(unique), as: UTF8.self)
        // json_each is the outer source: one indexed track lookup per ranked ID,
        // without a huge IN list or a correlated JSON scan for every library row.
        return ("json_each(?) played JOIN tracks t ON t.id=played.value", [.text(json)])
    }

    public func queryTracks(query: LibraryQuery = .init(), offset: Int = 0, limit: Int = 200) throws -> [Track] {
        let (from, sourceValues) = try source(query)
        let (whereSQL, values) = selection(query), (orderSQL, orderValues) = ordering(query)
        return try db.rows("SELECT \(Self.columns) FROM \(from) WHERE \(whereSQL) ORDER BY \(orderSQL) LIMIT ? OFFSET ?", sourceValues + values + orderValues + [.integer(Int64(max(0, min(limit, 1000)))), .integer(Int64(max(0, offset)))], transform: Self.decodeTrack)
    }

    public func trackCount(query: LibraryQuery = .init()) throws -> Int {
        let (from, sourceValues) = try source(query)
        let (sql, values) = selection(query)
        return try db.rows("SELECT COUNT(*) FROM \(from) WHERE \(sql)", sourceValues + values) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    public func searchSummary(query: LibraryQuery) throws -> (count: Int, singleAlbum: Bool) {
        guard query.isAlbumSearch else { return (try trackCount(query: query), false) }
        let (from, sourceValues) = try source(query)
        let (sql, values) = selection(query)
        // Match album sorting across artists, including compilations.
        let album = "COALESCE(NULLIF(TRIM(t.album, char(9,10,13,32)), ''), 'Unknown Album') COLLATE NOCASE"
        return try db.rows("SELECT COUNT(*), COUNT(DISTINCT \(album)) FROM \(from) WHERE \(sql)", sourceValues + values) {
            (Int(sqlite3_column_int64($0, 0)), sqlite3_column_int($0, 1) == 1)
        }.first ?? (0, false)
    }

    /// Check the current view's membership without fetching its IDs or metadata.
    public func containsTrack(id: String, query: LibraryQuery = .init()) throws -> Bool {
        let (from, sourceValues) = try source(query)
        let (sql, values) = selection(query)
        let found = try db.rows("SELECT 1 FROM \(from) WHERE t.id=? AND (\(sql)) LIMIT 1", sourceValues + [.text(id)] + values) { _ in true }.first ?? false
        try Task.checkCancellation()
        return found
    }

    public func trackIDs(query: LibraryQuery = .init()) throws -> [String] {
        let (from, sourceValues) = try source(query)
        let (sql, values) = selection(query), (order, orderValues) = ordering(query)
        return try db.rows("SELECT t.id FROM \(from) WHERE \(sql) ORDER BY \(order)", sourceValues + values + orderValues) { text($0, 0) }
    }

    /// Number the full view before filtering or sorting its visible rows. One SQL
    /// read keeps membership and positions consistent during library updates.
    public func trackOrderSnapshot(query: LibraryQuery = .init()) throws -> TrackOrderSnapshot {
        let (from, sourceValues) = try source(query)
        let (membership, membershipValues) = selection(query, includeSearch: false)
        let (baseOrder, baseValues) = positionOrdering(query, ascending: true)
        let (search, searchValues) = searchSelection(query)
        let (displayOrder, displayValues) = ordering(query, rankColumn: "t.played_rank", positionColumn: "t.list_position")
        let rank = query.mostPlayedIDs == nil ? "NULL" : "CAST(played.key AS INTEGER)"
        let sql = """
            WITH numbered AS (
                SELECT t.id,t.title,t.artist,t.album,t.album_artist,t.disc_number,t.track_number,t.duration,t.added_order,
                       ROW_NUMBER() OVER(ORDER BY \(baseOrder)) AS list_position,\(rank) AS played_rank
                FROM \(from) WHERE \(membership)
            )
            SELECT t.id,t.list_position FROM numbered t WHERE \(search) ORDER BY \(displayOrder)
            """
        let entries = try db.rows(sql, baseValues + sourceValues + membershipValues + searchValues + displayValues) {
            (text($0, 0), Int(sqlite3_column_int64($0, 1)))
        }
        try Task.checkCancellation()
        var ids: [String] = []
        var positions: [String: Int] = [:]
        ids.reserveCapacity(entries.count)
        positions.reserveCapacity(entries.count)
        for (id, position) in entries {
            ids.append(id)
            positions[id] = position
        }
        try Task.checkCancellation()
        return TrackOrderSnapshot(ids: ids, positions: positions)
    }

    /// A queue is a snapshot, unlike the paged table. This intentionally loads its
    /// metadata once; artwork and decoded audio are never included in these values.
    public func queueTracks(query: LibraryQuery = .init()) throws -> [Track] {
        let (from, sourceValues) = try source(query)
        let (sql, values) = selection(query), (order, orderValues) = ordering(query)
        return try db.rows("SELECT \(Self.columns) FROM \(from) WHERE \(sql) ORDER BY \(order)", sourceValues + values + orderValues, transform: Self.decodeTrack)
    }

    /// Percentage applies only after unavailable and unplayed tracks are excluded.
    /// Stable ID ties keep snapshots unchanged when cumulative totals do not reorder.
    public func mostPlayedTrackIDs(totals: [ListeningTotal], topPercent: Int = ListeningHistorySettings.defaultTopPercent) throws -> [String] {
        try Task.checkCancellation()
        let ranked = totals.filter { !$0.trackID.isEmpty && $0.seconds.isFinite && $0.seconds > 0 }
            .sorted { $0.seconds == $1.seconds ? $0.trackID < $1.trackID : $0.seconds > $1.seconds }
            .map(\.trackID)
        try Task.checkCancellation()
        guard !ranked.isEmpty else { return [] }
        let available = try trackIDs(query: LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: ranked))
        try Task.checkCancellation()
        let percent = ListeningHistorySettings(topPercent: topPercent).topPercent
        let count = Int(ceil(Double(available.count) * Double(percent) / 100))
        return Array(available.prefix(count))
    }

    public func track(id: String) throws -> Track? {
        try db.rows("SELECT \(Self.columns) FROM tracks t WHERE t.id=?", [.text(id)], transform: Self.decodeTrack).first
    }

    /// Preserve requested order and duplicates; omit IDs that no longer exist.
    /// Each query stays below SQLite's conservative parameter limit.
    public func tracks(ids: [String]) throws -> [Track] {
        let unique = Array(Set(ids))
        var byID: [String: Track] = [:]
        for start in stride(from: 0, to: unique.count, by: 500) {
            let batch = unique[start..<min(start + 500, unique.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let tracks = try db.rows("SELECT \(Self.columns) FROM tracks t WHERE t.id IN (\(placeholders))", batch.map(SQLValue.text), transform: Self.decodeTrack)
            for track in tracks { byID[track.id] = track }
        }
        return ids.compactMap { byID[$0] }
    }

    /// Permanently remove records only after their files were successfully
    /// trashed. The caller must stop in-flight scans before this operation so
    /// an older scan cannot import the removed records again.
    public func removeTracks(ids: [String]) throws {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return }
        try db.transaction {
            for start in stride(from: 0, to: unique.count, by: 500) {
                let batch = unique[start..<min(start + 500, unique.count)]
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                // Foreign keys remove tag membership, playlist entries and
                // exclusions while preserving every remaining row's position.
                try db.execute("DELETE FROM tracks WHERE id IN (\(placeholders))", batch.map(SQLValue.text))
            }
            let hasEmptyTags = try db.rows("SELECT 1 FROM tags WHERE NOT EXISTS(SELECT 1 FROM track_tags WHERE tag_id=tags.id) LIMIT 1") { _ in true }.first ?? false
            if hasEmptyTags {
                try db.execute("DELETE FROM tags WHERE NOT EXISTS(SELECT 1 FROM track_tags WHERE tag_id=tags.id)")
                // Removing the last member also removes the tag from playlist
                // rules; remaining match-all rules may now admit other tracks.
                try reconcilePlaylists()
            }
        }
    }

    /// Count each selected track once per tag, even if the input repeats an ID.
    public func tagCounts(trackIDs: [String]) throws -> [String: Int] {
        let unique = Array(Set(trackIDs))
        var counts: [String: Int] = [:]
        for start in stride(from: 0, to: unique.count, by: 500) {
            let batch = unique[start..<min(start + 500, unique.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try db.rows("SELECT tag_id,COUNT(*) FROM track_tags WHERE track_id IN (\(placeholders)) GROUP BY tag_id", batch.map(SQLValue.text)) {
                (text($0, 0), Int(sqlite3_column_int64($0, 1)))
            }
            for (tagID, count) in rows { counts[tagID, default: 0] += count }
        }
        return counts
    }

    public func scanRecords(root: String) throws -> [ScanRecord] {
        try db.rows("SELECT id,path,identity,size,modified,available FROM tracks WHERE root=? ORDER BY available DESC,added_order DESC", [.text(root)]) {
            ScanRecord(trackID: text($0, 0), fingerprint: FileFingerprint(path: text($0, 1), fileIdentity: text($0, 2), size: sqlite3_column_int64($0, 3), modified: sqlite3_column_double($0, 4)), isAvailable: sqlite3_column_int($0, 5) != 0)
        }
    }

    /// Snapshot only the selected files, preserving first-occurrence order and
    /// omitting records that no longer exist. Includes unavailable library rows.
    public func scanRecords(ids: [String]) throws -> [ScanRecord] {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        var records: [String: ScanRecord] = [:]
        for start in stride(from: 0, to: unique.count, by: 500) {
            let batch = unique[start..<min(start + 500, unique.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let found = try db.rows("SELECT id,path,identity,size,modified,available FROM tracks WHERE id IN (\(placeholders))", batch.map(SQLValue.text)) {
                ScanRecord(trackID: text($0, 0), fingerprint: FileFingerprint(path: text($0, 1), fileIdentity: text($0, 2), size: sqlite3_column_int64($0, 3), modified: sqlite3_column_double($0, 4)), isAvailable: sqlite3_column_int($0, 5) != 0)
            }
            for record in found { records[record.trackID] = record }
        }
        return unique.compactMap { records[$0] }
    }

    public func importBatch(_ tracks: [ScannedTrack], root: String, generation: String) throws {
        guard !tracks.isEmpty else { return }
        try db.transaction { try upsertTracks(tracks, root: root, generation: generation) }
    }

    private func upsertTracks(_ tracks: [ScannedTrack], root: String, generation: String) throws {
        for item in tracks {
            try Task.checkCancellation()
            let t = item.track, f = item.fingerprint
            try db.execute("INSERT INTO tracks(id,root,path,title,artist,album,album_artist,track_number,track_total,disc_number,disc_total,duration,available,identity,size,modified,seen,added_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET root=excluded.root,path=excluded.path,title=excluded.title,artist=excluded.artist,album=excluded.album,album_artist=excluded.album_artist,track_number=excluded.track_number,track_total=excluded.track_total,disc_number=excluded.disc_number,disc_total=excluded.disc_total,duration=excluded.duration,available=excluded.available,identity=excluded.identity,size=excluded.size,modified=excluded.modified,seen=excluded.seen", [.text(t.id),.text(root),.text(f.path),.text(t.title),.text(t.artist),.text(t.album),.text(t.albumArtist),.integer(Int64(t.trackNumber)),.integer(Int64(t.trackTotal)),.integer(Int64(t.discNumber)),.integer(Int64(t.discTotal)),.real(t.duration),.integer(t.isAvailable ? 1 : 0),.text(f.fileIdentity),.integer(f.size),.real(f.modified),.text(generation),.real(Date().timeIntervalSince1970)])
        }
    }

    /// Publish one complete reconciliation. Relocations release their old active
    /// paths inside this transaction, so swaps and overwritten historical paths
    /// never expose an intermediate index or lose playlist/tag identity.
    func commitScan(root: String, imports: [ScannedTrack], seenIDs: Set<String>, removedIDs: Set<String>, full: Bool) throws {
        try Task.checkCancellation()
        let generation = UUID().uuidString
        try db.transaction {
            for id in removedIDs.union(imports.map { $0.track.id }) {
                try Task.checkCancellation()
                try db.execute("UPDATE tracks SET available=0 WHERE id=?", [.text(id)])
            }
            if full { try db.execute("UPDATE tracks SET available=0 WHERE root<>?", [.text(root)]) }
            try upsertTracks(imports, root: root, generation: generation)
            for id in seenIDs {
                try Task.checkCancellation()
                try db.execute("UPDATE tracks SET seen=?,available=1 WHERE id=?", [.text(generation), .text(id)])
            }
            try reconcilePlaylists()
            try Task.checkCancellation()
        }
    }

    public func markSeen(_ ids: [String], generation: String) throws {
        guard !ids.isEmpty else { return }
        try db.transaction {
            for id in ids { try db.execute("UPDATE tracks SET seen=?,available=1 WHERE id=?", [.text(generation),.text(id)]) }
        }
    }

    /// Only call complete=true when the whole root was traversed without access errors.
    public func finishScan(root: String, generation: String, complete: Bool) throws {
        try Task.checkCancellation()
        try db.transaction {
            if complete {
                // The app has one selected root. Keep old records for playlists and tags,
                // but do not present previously selected folders as an active library.
                try db.execute("UPDATE tracks SET available=0 WHERE root<>? OR seen<>?", [.text(root),.text(generation)])
            }
            try reconcilePlaylists()
        }
    }

    public func tags() throws -> [Tag] {
        try db.rows("SELECT id,name FROM tags ORDER BY sidebar_position,id") { Tag(id: text($0, 0), name: text($0, 1)) }
    }

    public func tags(for trackID: String) throws -> [Tag] {
        try db.rows("SELECT t.id,t.name FROM tags t JOIN track_tags tt ON tt.tag_id=t.id WHERE tt.track_id=? ORDER BY t.sidebar_position,t.id", [.text(trackID)]) { Tag(id: text($0, 0), name: text($0, 1)) }
    }

    public func reorderTags(orderedIDs: [String]) throws {
        try reorderSidebarCollection(.tags, orderedIDs: orderedIDs)
    }

    /// Tag creation and its initial membership are one operation, so failed
    /// assignments cannot leave an empty tag behind or race startup cleanup.
    public func createTag(name: String, trackIDs: [String]) throws -> Tag {
        let ids = Set(trackIDs)
        guard !ids.isEmpty else { throw LibraryError("Select at least one track for the tag.") }
        return try db.transaction {
            let tag = try createTag(name: name)
            for trackID in ids {
                try db.execute("INSERT OR IGNORE INTO track_tags(track_id,tag_id) VALUES(?,?)", [.text(trackID), .text(tag.id)])
            }
            try reconcilePlaylists()
            return tag
        }
    }

    // Internal primitive for the atomic creation path and storage fixtures.
    func createTag(name: String) throws -> Tag {
        let name = Tag.normalizedName(name)
        guard !name.isEmpty else { throw LibraryError("Enter a tag name.") }
        let key = name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        if let existing = try db.rows("SELECT id,name FROM tags WHERE name_key=?", [.text(key)], transform: { Tag(id: text($0, 0), name: text($0, 1)) }).first { return existing }
        let tag = Tag(id: UUID().uuidString, name: name)
        let position = try nextSidebarPosition(.tags)
        try db.execute("INSERT INTO tags(id,name,name_key,sidebar_position) VALUES(?,?,?,?)", [.text(tag.id),.text(name),.text(key),.integer(position)])
        return tag
    }

    public func setTag(id: String, trackIDs: [String], present: Bool) throws {
        try db.transaction {
            for trackID in Set(trackIDs) {
                if present { try db.execute("INSERT OR IGNORE INTO track_tags(track_id,tag_id) VALUES(?,?)", [.text(trackID),.text(id)]) }
                else { try db.execute("DELETE FROM track_tags WHERE track_id=? AND tag_id=?", [.text(trackID),.text(id)]) }
            }
            if !present {
                try db.execute("DELETE FROM tags WHERE id=? AND NOT EXISTS(SELECT 1 FROM track_tags WHERE tag_id=?)", [.text(id), .text(id)])
            }
            try reconcilePlaylists()
        }
    }

    public func deleteTag(id: String) throws {
        try db.transaction {
            try db.execute("DELETE FROM tags WHERE id=?", [.text(id)])
            try reconcilePlaylists()
        }
    }

    public func renameTag(id: String, name: String) throws {
        let name = Tag.normalizedName(name)
        guard !name.isEmpty else { throw LibraryError("Enter a tag name.") }
        let key = name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        try db.transaction {
            guard try !db.rows("SELECT id FROM tags WHERE id=?", [.text(id)], transform: { text($0, 0) }).isEmpty else {
                throw LibraryError("This tag no longer exists.")
            }
            guard try db.rows("SELECT id FROM tags WHERE name_key=? AND id<>?", [.text(key), .text(id)], transform: { text($0, 0) }).isEmpty else {
                throw LibraryError("A tag with this name already exists.")
            }
            try db.execute("UPDATE tags SET name=?,name_key=? WHERE id=?", [.text(name),.text(key),.text(id)])
        }
    }

    public func playlists() throws -> [Playlist] {
        try Self.playlists(db)
    }

    public func reorderPlaylists(orderedIDs: [String]) throws {
        try reorderSidebarCollection(.playlists, orderedIDs: orderedIDs)
    }

    private static func playlists(_ db: Database) throws -> [Playlist] {
        let memberships = try db.rows("SELECT playlist_id,tag_id FROM playlist_tags ORDER BY tag_id") { (text($0, 0), text($0, 1)) }
        var tagIDs: [String: [String]] = [:]
        for (playlistID, tagID) in memberships { tagIDs[playlistID, default: []].append(tagID) }
        return try db.rows("SELECT id,name,match_all FROM playlists ORDER BY sidebar_position,id") {
            let id = text($0, 0)
            return Playlist(id: id, name: text($0, 1), tagIDs: tagIDs[id] ?? [], matchAll: sqlite3_column_int($0, 2) != 0)
        }
    }

    public func createPlaylist(name: String, tagIDs: [String] = [], matchAll: Bool = false) throws -> Playlist {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError("Enter a playlist name.") }
        let playlist = Playlist(id: UUID().uuidString, name: name, tagIDs: Array(Set(tagIDs)).sorted(), matchAll: matchAll)
        try db.transaction {
            let position = try nextSidebarPosition(.playlists)
            try db.execute("INSERT INTO playlists(id,name,match_all,sidebar_position) VALUES(?,?,?,?)", [.text(playlist.id),.text(name),.integer(matchAll ? 1 : 0),.integer(position)])
            for tag in playlist.tagIDs { try db.execute("INSERT INTO playlist_tags(playlist_id,tag_id) VALUES(?,?)", [.text(playlist.id),.text(tag)]) }
            try reconcilePlaylist(playlist)
        }
        return playlist
    }

    public func renamePlaylist(id: String, name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError("Enter a playlist name.") }
        try db.execute("UPDATE playlists SET name=? WHERE id=?", [.text(name),.text(id)])
    }

    public func deletePlaylist(id: String) throws { try db.execute("DELETE FROM playlists WHERE id=?", [.text(id)]) }

    private enum SidebarCollection: String {
        case tags, playlists
    }

    private func nextSidebarPosition(_ collection: SidebarCollection) throws -> Int64 {
        try db.rows("SELECT COALESCE(MAX(sidebar_position),-1)+1 FROM \(collection.rawValue)") { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    /// Reject incomplete or stale snapshots before writing any positions. Track
    /// membership and the saved song order within each playlist are independent.
    private func reorderSidebarCollection(_ collection: SidebarCollection, orderedIDs: [String]) throws {
        try db.transaction {
            let members = try db.rows("SELECT id FROM \(collection.rawValue)") { text($0, 0) }
            guard members.count == orderedIDs.count, Set(members) == Set(orderedIDs) else {
                throw LibraryError("The \(collection.rawValue) changed. Refresh them before reordering.")
            }
            for (position, id) in orderedIDs.enumerated() {
                try db.execute("UPDATE \(collection.rawValue) SET sidebar_position=? WHERE id=?", [.integer(Int64(position)), .text(id)])
            }
        }
    }

    public func updatePlaylistTags(id: String, tagIDs: [String], matchAll: Bool, readdedTagIDs: [String] = []) throws {
        try db.transaction {
            let previous = Set(try db.rows("SELECT tag_id FROM playlist_tags WHERE playlist_id=?", [.text(id)]) { text($0, 0) })
            let selected = Set(tagIDs)
            try db.execute("UPDATE playlists SET match_all=? WHERE id=?", [.integer(matchAll ? 1 : 0),.text(id)])
            try db.execute("DELETE FROM playlist_tags WHERE playlist_id=?", [.text(id)])
            for tag in selected { try db.execute("INSERT INTO playlist_tags(playlist_id,tag_id) VALUES(?,?)", [.text(id),.text(tag)]) }
            let restored = selected.subtracting(previous).union(selected.intersection(readdedTagIDs))
            try clearPlaylistExclusions(id: id, tagIDs: restored)
            try reconcilePlaylist(Playlist(id: id, name: "", tagIDs: Array(selected), matchAll: matchAll))
        }
    }

    /// Extend an existing tag playlist without converting a manual playlist or
    /// overwriting rules that changed since the drag began.
    public func addTagsToPlaylist(id: String, tagIDs: [String]) throws {
        try db.transaction {
            guard var playlist = try playlists().first(where: { $0.id == id }) else {
                throw LibraryError("This playlist no longer exists.")
            }
            guard !playlist.tagIDs.isEmpty else {
                throw LibraryError("Only tag playlists accept tag drops.")
            }
            let requested = Set(tagIDs)
            guard !requested.isEmpty else { return }
            let added = requested.subtracting(playlist.tagIDs)
            for tagID in added {
                try db.execute("INSERT INTO playlist_tags(playlist_id,tag_id) VALUES(?,?)", [.text(id), .text(tagID)])
            }
            playlist.tagIDs = Array(Set(playlist.tagIDs).union(added)).sorted()
            try clearPlaylistExclusions(id: id, tagIDs: requested)
            try reconcilePlaylist(playlist)
        }
    }

    /// An explicit tag addition restores its excluded songs, including when the
    /// tag is already a rule. Other exclusions and match-all rules stay intact.
    private func clearPlaylistExclusions(id: String, tagIDs: Set<String>) throws {
        for tagID in tagIDs {
            try db.execute("DELETE FROM playlist_exclusions WHERE playlist_id=? AND track_id IN (SELECT track_id FROM track_tags WHERE tag_id=?)", [.text(id), .text(tagID)])
        }
    }

    public func addToPlaylist(id: String, trackIDs: [String]) throws {
        try db.transaction {
            var position = try nextPosition(id)
            for trackID in trackIDs {
                try db.execute("DELETE FROM playlist_exclusions WHERE playlist_id=? AND track_id=?", [.text(id),.text(trackID)])
                try db.execute("INSERT INTO playlist_entries(playlist_id,track_id,position,manual) VALUES(?,?,?,1) ON CONFLICT(playlist_id,track_id) DO UPDATE SET manual=1", [.text(id),.text(trackID),.integer(position)])
                position += 1
            }
        }
    }

    public func removeFromPlaylist(id: String, trackIDs: [String]) throws {
        try db.transaction {
            for trackID in Set(trackIDs) {
                try db.execute("DELETE FROM playlist_entries WHERE playlist_id=? AND track_id=?", [.text(id),.text(trackID)])
                try db.execute("INSERT OR IGNORE INTO playlist_exclusions(playlist_id,track_id) VALUES(?,?)", [.text(id),.text(trackID)])
            }
        }
    }

    public func restoreExcludedTracks(playlistID: String) throws {
        try db.transaction {
            try db.execute("DELETE FROM playlist_exclusions WHERE playlist_id=?", [.text(playlistID)])
            try reconcilePlaylists()
        }
    }

    /// The caller must supply the complete playlist order, preventing filtered-view data loss.
    public func reorderPlaylist(id: String, orderedIDs: [String]) throws {
        try db.transaction {
            let members = try db.rows("SELECT track_id FROM playlist_entries WHERE playlist_id=?", [.text(id)]) { text($0, 0) }
            guard Set(members) == Set(orderedIDs), orderedIDs.count == members.count else { throw LibraryError("Playlist changed. Refresh it before reordering.") }
            for (position, trackID) in orderedIDs.enumerated() {
                try db.execute("UPDATE playlist_entries SET position=? WHERE playlist_id=? AND track_id=?", [.integer(Int64(position)),.text(id),.text(trackID)])
            }
        }
    }

    private func nextPosition(_ playlistID: String) throws -> Int64 {
        try Self.nextPosition(playlistID, db: db)
    }

    private static func nextPosition(_ playlistID: String, db: Database) throws -> Int64 {
        try db.rows("SELECT COALESCE(MAX(position),-1)+1 FROM playlist_entries WHERE playlist_id=?", [.text(playlistID)]) { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    private func reconcilePlaylists() throws { try Self.reconcilePlaylists(db) }

    private static func reconcilePlaylists(_ db: Database) throws {
        for playlist in try playlists(db) { try reconcilePlaylist(playlist, db: db) }
    }

    private func reconcilePlaylist(_ playlist: Playlist) throws {
        try Self.reconcilePlaylist(playlist, db: db)
    }

    private static func reconcilePlaylist(_ playlist: Playlist, db: Database) throws {
        let placeholders = Array(repeating: "?", count: playlist.tagIDs.count).joined(separator: ",")
        let matches: [String]
        if playlist.tagIDs.isEmpty { matches = [] }
        else {
            let having = playlist.matchAll ? "HAVING COUNT(DISTINCT tt.tag_id)=\(playlist.tagIDs.count)" : ""
            matches = try db.rows("SELECT t.id FROM tracks t JOIN track_tags tt ON tt.track_id=t.id WHERE tt.tag_id IN (\(placeholders)) GROUP BY t.id \(having) ORDER BY t.title COLLATE NOCASE,t.id", playlist.tagIDs.map(SQLValue.text)) { text($0, 0) }
        }
        let eligible = Set(matches)
        let existing = try db.rows("SELECT track_id,manual FROM playlist_entries WHERE playlist_id=?", [.text(playlist.id)]) { (text($0, 0),sqlite3_column_int($0, 1) != 0) }
        let existingIDs = Set(existing.map(\.0))
        for (id, manual) in existing where !manual && !eligible.contains(id) {
            try db.execute("DELETE FROM playlist_entries WHERE playlist_id=? AND track_id=?", [.text(playlist.id),.text(id)])
        }
        let excluded = Set(try db.rows("SELECT track_id FROM playlist_exclusions WHERE playlist_id=?", [.text(playlist.id)]) { text($0, 0) })
        var position = try nextPosition(playlist.id, db: db)
        for id in matches where !existingIDs.contains(id) && !excluded.contains(id) {
            try db.execute("INSERT INTO playlist_entries(playlist_id,track_id,position,manual) VALUES(?,?,?,0)", [.text(playlist.id),.text(id),.integer(position)])
            position += 1
        }
    }
}
