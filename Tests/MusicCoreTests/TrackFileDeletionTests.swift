import Foundation
import Testing
@testable import MusicCore

struct TrackFileDeletionTests {
    private func makeDirectories() throws -> (base: URL, root: URL, trash: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MusicDeletion-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music"), trash = base.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        return (base, root, trash)
    }

    private func record(_ url: URL, id: String? = nil) throws -> ScanRecord {
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        let identity = "\(values[.systemNumber] ?? ""):\(values[.systemFileNumber] ?? url.path)"
        return ScanRecord(trackID: id ?? url.lastPathComponent,
                          fingerprint: FileFingerprint(path: url.path, fileIdentity: identity, size: 1, modified: 1), isAvailable: true)
    }

    @Test func partialFailureKeepsFailedFilesAndReportsOnlySuccessfulIDs() throws {
        let (base, root, trash) = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: base) }
        let good = root.appendingPathComponent("good.mp3"), blocked = root.appendingPathComponent("blocked.m4a")
        try Data([1, 2, 3]).write(to: good)
        try Data([4, 5, 6]).write(to: blocked)
        let goodRecord = try record(good), blockedRecord = try record(blocked)
        var calls = 0
        let result = try TrackFileDeletion.moveToTrash(records: [goodRecord, blockedRecord, goodRecord], root: root) { url in
            calls += 1
            // A missing Trash destination is a failure, not a missing source.
            if url == blocked { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        #expect(calls == 2)
        #expect(result.removedIDs == [goodRecord.trackID])
        #expect(result.removedPaths == [good.path])
        #expect(result.failures.count == 1)
        #expect(try Data(contentsOf: trash.appendingPathComponent(good.lastPathComponent)) == Data([1, 2, 3]))
        #expect(try Data(contentsOf: blocked) == Data([4, 5, 6]))
    }

    @Test func missingFileRemovesItsEntryButUnavailableRootDoesNot() throws {
        let (base, root, _) = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: base) }
        let missing = ScanRecord(trackID: "missing", fingerprint: FileFingerprint(path: root.appendingPathComponent("missing.mp3").path, fileIdentity: "old", size: 1, modified: 1), isAvailable: false)
        var calls = 0
        let result = try TrackFileDeletion.moveToTrash(records: [missing], root: root) { _ in calls += 1 }
        #expect(result.removedIDs == ["missing"])
        #expect(result.failures.isEmpty)
        #expect(calls == 0)
        try FileManager.default.removeItem(at: root)
        #expect(throws: (any Error).self) {
            try TrackFileDeletion.moveToTrash(records: [missing], root: root) { _ in calls += 1 }
        }
        #expect(calls == 0)
    }

    @Test func rejectsReplacedFilesDirectoriesSymlinksAndFilesOutsideRoot() throws {
        let (base, root, _) = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = root.appendingPathComponent("replaced.mp3")
        try Data([1]).write(to: file)
        let old = try record(file)
        // Keep the old inode allocated so the replacement cannot reuse it.
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("old.mp3"))
        try Data([2]).write(to: file)
        let directory = root.appendingPathComponent("folder.mp3")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outside = base.appendingPathComponent("music-other/song.mp3")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([3]).write(to: outside)
        let link = root.appendingPathComponent("link.mp3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let parentLink = root.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: outside.deletingLastPathComponent())
        let redirected = parentLink.appendingPathComponent("song.mp3")
        let records = try [old, record(directory), record(outside), record(link), record(redirected, id: "redirected")]
        var calls = 0
        let result = try TrackFileDeletion.moveToTrash(records: records, root: root) { _ in calls += 1 }
        #expect(result.removedIDs.isEmpty)
        #expect(result.failures.count == 5)
        #expect(calls == 0)
        #expect(try Data(contentsOf: file) == Data([2]))
        #expect(try Data(contentsOf: outside) == Data([3]))
    }

    @Test func losingRootDuringBatchKeepsUnprocessedLibraryEntries() throws {
        let (base, root, trash) = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: base) }
        let first = root.appendingPathComponent("first.mp3"), second = root.appendingPathComponent("second.mp3")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let records = try [record(first), record(second)]
        let detached = base.appendingPathComponent("detached")
        let result = try TrackFileDeletion.moveToTrash(records: records, root: root) { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            try FileManager.default.moveItem(at: root, to: detached)
        }
        #expect(result.removedIDs == ["first.mp3"])
        #expect(result.failures.count == 1)
        #expect(try Data(contentsOf: detached.appendingPathComponent("second.mp3")) == Data([2]))
    }
}
