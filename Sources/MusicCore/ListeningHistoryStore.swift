import Foundation
import CSQLite

public struct ListeningHistorySettings: Equatable, Sendable {
    public static let defaultRetentionDays = 14
    public static let defaultTopPercent = 75
    public static let retentionRange = 1...3650
    public static let percentageRange = 1...100
    public let retentionDays: Int
    public let topPercent: Int

    public init(retentionDays: Int = defaultRetentionDays, topPercent: Int = defaultTopPercent) {
        self.retentionDays = min(Self.retentionRange.upperBound, max(Self.retentionRange.lowerBound, retentionDays))
        self.topPercent = min(Self.percentageRange.upperBound, max(Self.percentageRange.lowerBound, topPercent))
    }
}

public struct ListeningTotal: Equatable, Sendable {
    public let trackID: String
    public let seconds: Double
    public init(trackID: String, seconds: Double) { self.trackID = trackID; self.seconds = seconds }
}

/// Optional statistics live in their own database: write, permission, or schema
/// failures cannot alter the library index or hold its actor/connection busy.
/// Callers catch errors and keep playback independent of this best-effort store.
public actor ListeningHistoryStore {
    private let db: Database
    private var retentionDays: Int

    public init(url: URL, retentionDays: Int = ListeningHistorySettings.defaultRetentionDays, now: Date = Date()) throws {
        try Task.checkCancellation()
        let database = try Database(url: url)
        db = database
        self.retentionDays = ListeningHistorySettings(retentionDays: retentionDays).retentionDays
        try Self.migrate(database)
        let cutoff = Self.cutoff(days: self.retentionDays, now: now)
        if cutoff.isFinite {
            try database.transaction {
                try Task.checkCancellation()
                try database.execute("DELETE FROM listening_events WHERE recorded_at < ?", [.real(cutoff)])
                try Task.checkCancellation()
            }
        }
    }

    /// Retention belongs to the actor, not to queued write snapshots. A stale
    /// buffered event cannot reintroduce data after the user shortens retention.
    public func setRetentionDays(_ days: Int, now: Date = Date()) throws {
        try Task.checkCancellation()
        guard now.timeIntervalSince1970.isFinite else { return }
        let proposedDays = ListeningHistorySettings(retentionDays: days).retentionDays
        try db.transaction { try deleteExpired(days: proposedDays, now: now) }
        // Keep memory and disk policy consistent if deletion fails or is cancelled.
        retentionDays = proposedDays
    }

    /// A sample timestamp is independent of the time of its eventual database write.
    /// Ignore expired, future, empty, or invalid samples instead of poisoning totals.
    public func record(trackID: String, seconds: Double, at: Date = Date(), now: Date = Date()) throws {
        try Task.checkCancellation()
        guard !trackID.isEmpty, seconds.isFinite, seconds > 0, seconds <= 86_400,
              at.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite else { return }
        let cutoff = Self.cutoff(days: retentionDays, now: now)
        try db.transaction {
            try deleteExpired(days: retentionDays, now: now)
            guard at.timeIntervalSince1970 >= cutoff, at <= now else { return }
            try db.execute("INSERT INTO listening_events(track_id,recorded_at,seconds) VALUES(?,?,?) ON CONFLICT(track_id,recorded_at) DO UPDATE SET seconds=seconds+excluded.seconds", [.text(trackID), .real(at.timeIntervalSince1970), .real(seconds)])
            try Task.checkCancellation()
        }
    }

    public func totals(now: Date = Date()) throws -> [ListeningTotal] {
        try Task.checkCancellation()
        guard now.timeIntervalSince1970.isFinite else { return [] }
        return try db.transaction {
            try deleteExpired(days: retentionDays, now: now)
            // A wall-clock rollback can put existing samples in the future. Keep
            // them for when the clock catches up, but exclude them from this window.
            let result = try db.rows("SELECT track_id,SUM(seconds) AS total FROM listening_events WHERE recorded_at<=? GROUP BY track_id HAVING total>0 ORDER BY total DESC,track_id", [.real(now.timeIntervalSince1970)]) {
                ListeningTotal(trackID: text($0, 0), seconds: sqlite3_column_double($0, 1))
            }.filter { $0.seconds.isFinite }
            try Task.checkCancellation()
            return result
        }
    }

    public func purge(now: Date = Date()) throws {
        try Task.checkCancellation()
        guard now.timeIntervalSince1970.isFinite else { return }
        try db.transaction { try deleteExpired(days: retentionDays, now: now) }
    }

    /// Called inside a transaction so cancellation during a SQLite lock wait rolls
    /// back deletions, instead of leaving a cancelled settings request half-applied.
    private func deleteExpired(days: Int, now: Date) throws {
        try Task.checkCancellation()
        try db.execute("DELETE FROM listening_events WHERE recorded_at < ?", [.real(Self.cutoff(days: days, now: now))])
        try Task.checkCancellation()
    }

    private static func cutoff(days: Int, now: Date) -> Double {
        now.timeIntervalSince1970 - Double(days) * 86_400
    }

    private static func migrate(_ db: Database) throws {
        try db.transaction {
            let version = try db.rows("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first ?? 0
            guard version <= 1 else { throw LibraryError("This listening history was created by a newer version of Music.") }
            if version == 0 {
                try db.execute("CREATE TABLE listening_events(track_id TEXT NOT NULL,recorded_at REAL NOT NULL,seconds REAL NOT NULL CHECK(seconds>0),PRIMARY KEY(track_id,recorded_at))")
                try db.execute("CREATE INDEX listening_expiry ON listening_events(recorded_at)")
                try db.execute("PRAGMA user_version=1")
            }
        }
    }
}
