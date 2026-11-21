import Foundation
import Testing
@testable import MusicCore

struct ListeningHistoryTests {
    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func rollingWindowIncludesBoundaryThenPermanentlyExpiresOlderSamples() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningWindow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), now: now)
        try await history.record(trackID: "A", seconds: 100, at: now.addingTimeInterval(-14 * day), now: now)
        try await history.record(trackID: "A", seconds: 50, at: now.addingTimeInterval(-13 * day), now: now)
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 150)])
        #expect(try await history.totals(now: now.addingTimeInterval(day)) == [ListeningTotal(trackID: "A", seconds: 50)])
        try await history.setRetentionDays(30, now: now.addingTimeInterval(day))
        #expect(try await history.totals(now: now.addingTimeInterval(day)) == [ListeningTotal(trackID: "A", seconds: 50)])
    }

    @Test func shorteningRetentionRejectsStaleQueuedSamplesAndSurvivesReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningRetention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ListeningHistory.sqlite")
        let history = try ListeningHistoryStore(url: url, now: now)
        try await history.record(trackID: "A", seconds: 500, at: now.addingTimeInterval(-10 * day), now: now)
        try await history.record(trackID: "A", seconds: 25, at: now, now: now)
        try await history.setRetentionDays(1, now: now)
        // This buffered sample predates the policy change but arrives afterward.
        try await history.record(trackID: "A", seconds: 300, at: now.addingTimeInterval(-10 * day), now: now)
        try await history.setRetentionDays(30, now: now)
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 25)])
        let reopened = try ListeningHistoryStore(url: url, retentionDays: 30, now: now)
        #expect(try await reopened.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 25)])
    }

    @Test func invalidSamplesCannotPoisonTotalsAndSettingsAreBounded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningValidation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), now: now)
        for seconds in [Double.nan, .infinity, -.infinity, -1, 0, .greatestFiniteMagnitude] {
            try await history.record(trackID: "invalid", seconds: seconds, at: now, now: now)
        }
        try await history.record(trackID: "", seconds: 1, at: now, now: now)
        try await history.record(trackID: "future", seconds: 1, at: now.addingTimeInterval(10), now: now)
        try await history.record(trackID: "B", seconds: 10, at: now, now: now)
        try await history.record(trackID: "A", seconds: 6, at: now, now: now)
        try await history.record(trackID: "A", seconds: 4, at: now, now: now)
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 10), ListeningTotal(trackID: "B", seconds: 10)])
        #expect(ListeningHistorySettings().retentionDays == 14)
        #expect(ListeningHistorySettings().topPercent == 75)
        #expect(ListeningHistorySettings(retentionDays: .min, topPercent: .min) == ListeningHistorySettings(retentionDays: 1, topPercent: 1))
        #expect(ListeningHistorySettings(retentionDays: .max, topPercent: .max) == ListeningHistorySettings(retentionDays: 3650, topPercent: 100))
    }

    @Test func cancelledRetentionChangeCannotDeleteHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningCancellation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), now: now)
        try await history.record(trackID: "A", seconds: 100, at: now.addingTimeInterval(-10 * day), now: now)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await history.setRetentionDays(1, now: now)
                Issue.record("Cancelled retention update should be discarded")
            } catch is CancellationError {
            } catch { Issue.record("Unexpected error: \(error)") }
        }
        await cancelled.value
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 100)])
    }

    @Test func corruptOptionalHistoryDoesNotTouchMainLibrary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningIsolation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        let track = Track(id: "A", path: "/music/A.m4a", title: "A")
        try await library.importBatch([ScannedTrack(track: track, fingerprint: FileFingerprint(path: track.path, fileIdentity: "A", size: 1, modified: 1))], root: "/music", generation: "seed")
        let historyURL = directory.appendingPathComponent("ListeningHistory.sqlite")
        try Data("This is not a database".utf8).write(to: historyURL)
        #expect(throws: LibraryError.self) { _ = try ListeningHistoryStore(url: historyURL, now: now) }
        #expect(try await library.trackIDs() == ["A"])
        #expect(try await library.track(id: "A")?.title == "A")
    }

    @Test func clockRollbackExcludesFutureSamplesWithoutDeletingThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningClock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), now: now)
        try await history.record(trackID: "A", seconds: 100, at: now, now: now)
        #expect(try await history.totals(now: now.addingTimeInterval(-day)).isEmpty)
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 100)])
        try await history.record(trackID: "old", seconds: 50, at: now.addingTimeInterval(-10 * day), now: now)
        try await history.setRetentionDays(1, now: Date(timeIntervalSince1970: .nan))
        try await history.purge(now: Date(timeIntervalSince1970: .infinity))
        #expect(try await history.totals(now: now).count == 2)
    }

    @Test func cancelledWritesAndPurgesCannotChangeHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningCancelledWrites-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), now: now)
        try await history.record(trackID: "A", seconds: 100, at: now, now: now)
        let write = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await history.record(trackID: "B", seconds: 50, at: now, now: now)
                Issue.record("Cancelled writes must be discarded")
            } catch is CancellationError { }
            catch { Issue.record("Unexpected error: \(error)") }
        }
        await write.value
        let purge = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await history.purge(now: now.addingTimeInterval(20 * day))
                Issue.record("Cancelled purges must not delete data")
            } catch is CancellationError { }
            catch { Issue.record("Unexpected error: \(error)") }
        }
        await purge.value
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 100)])
    }

    @Test func failedRetentionChangeKeepsThePreviousPolicyAndData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningRetentionFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ListeningHistory.sqlite")
        let history = try ListeningHistoryStore(url: url, now: now)
        try await history.record(trackID: "A", seconds: 100, at: now.addingTimeInterval(-10 * day), now: now)
        let db = try Database(url: url)
        try db.execute("CREATE TRIGGER reject_expiry BEFORE DELETE ON listening_events BEGIN SELECT RAISE(ABORT,'simulated write failure'); END")
        do {
            try await history.setRetentionDays(1, now: now)
            Issue.record("The simulated deletion failure should throw")
        } catch is LibraryError { }
        try db.execute("DROP TRIGGER reject_expiry")
        try await history.record(trackID: "B", seconds: 50, at: now.addingTimeInterval(-10 * day), now: now)
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 100), ListeningTotal(trackID: "B", seconds: 50)])
    }

    @Test func failedRecordRollsBackItsExpiryDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicListeningRecordFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ListeningHistory.sqlite")
        let history = try ListeningHistoryStore(url: url, now: now)
        try await history.record(trackID: "A", seconds: 100, at: now, now: now)
        let db = try Database(url: url)
        try db.execute("CREATE TRIGGER reject_record BEFORE INSERT ON listening_events BEGIN SELECT RAISE(ABORT,'simulated write failure'); END")
        let later = now.addingTimeInterval(20 * day)
        do {
            try await history.record(trackID: "B", seconds: 50, at: later, now: later)
            Issue.record("The simulated insert failure should throw")
        } catch is LibraryError { }
        try db.execute("DROP TRIGGER reject_record")
        #expect(try await history.totals(now: now) == [ListeningTotal(trackID: "A", seconds: 100)])
    }

}
