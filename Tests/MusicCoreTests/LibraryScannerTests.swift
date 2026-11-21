import Foundation
import Testing
@testable import MusicCore

struct LibraryScannerTests {
    @Test func indexesSupportedFilesAndKeepsIdentityAcrossRename() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceScan-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = root.appendingPathComponent("Original.M4A")
        let fixture = try #require(Bundle.module.url(forResource: "tone", withExtension: "m4a", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: fixture, to: source)
        try Data("Ignored".utf8).write(to: root.appendingPathComponent("notes.txt"))
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        let first = try await scanner.scan(root: root)
        #expect(first.complete)
        #expect(first.discovered == 1)
        #expect(first.updated == 1)
        let tracks = try await store.queryTracks()
        let original = try #require(tracks.first)
        #expect(original.duration > 0)
        let second = try await scanner.scan(root: root)
        #expect(second.updated == 0)
        let tag = try await store.createTag(name: "Keep")
        try await store.setTag(id: tag.id, trackIDs: [original.id], present: true)
        let renamed = root.appendingPathComponent("Renamed.m4a")
        try FileManager.default.moveItem(at: source, to: renamed)
        let third = try await scanner.scan(root: root)
        #expect(third.updated == 1)
        let renamedTrack = try await store.track(id: original.id)
        #expect(renamedTrack.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path } == renamed.resolvingSymlinksInPath().path)
        #expect(try await store.tags(for: original.id) == [tag])
        try FileManager.default.removeItem(at: renamed)
        _ = try await scanner.scan(root: root)
        #expect(try await store.trackCount() == 0)
        #expect(try await store.track(id: original.id)?.isAvailable == false)
    }

    @Test func missingRootPreservesLibrary() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceMissing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let root = base.appendingPathComponent("unavailable")
        let track = Track(id: "retained", path: root.appendingPathComponent("a.mp3").path, title: "Retained")
        try await store.importBatch([ScannedTrack(track: track, fingerprint: FileFingerprint(path: track.path, fileIdentity: "1", size: 1, modified: 1))], root: root.path, generation: "old")
        do {
            _ = try await LibraryScanner(store: store).scan(root: root)
            Issue.record("An unavailable root should fail reconciliation")
        } catch { }
        #expect(try await store.trackCount() == 1)
    }
    @Test func cancelledScanPreservesUnseenTracks() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceCancelled-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let track = Track(id: "retained", path: root.appendingPathComponent("a.mp3").path, title: "Retained")
        try await store.importBatch([ScannedTrack(track: track, fingerprint: FileFingerprint(path: track.path, fileIdentity: "1", size: 1, modified: 1))], root: root.path, generation: "old")
        let scanner = LibraryScanner(store: store)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await scanner.scan(root: root)
        }
        do {
            _ = try await task.value
            Issue.record("A cancelled scan should throw")
        } catch is CancellationError { }
        #expect(try await store.trackCount() == 1)
        #expect(try await store.track(id: "retained")?.isAvailable == true)
    }

    @Test func renameAndReplacementKeepSeparateIDsAndOriginalMembership() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceRenameReplace-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try #require(Bundle.module.url(forResource: "tone", withExtension: "m4a", subdirectory: "Fixtures"))
        let source = root.appendingPathComponent("A.m4a")
        let renamed = root.appendingPathComponent("B.m4a")
        try FileManager.default.copyItem(at: fixture, to: source)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        _ = try await scanner.scan(root: root)
        let original = try #require(try await store.queryTracks().first)
        let tag = try await store.createTag(name: "Original")
        try await store.setTag(id: tag.id, trackIDs: [original.id], present: true)
        let playlist = try await store.createPlaylist(name: "Original")
        try await store.addToPlaylist(id: playlist.id, trackIDs: [original.id])
        try FileManager.default.moveItem(at: source, to: renamed)
        try FileManager.default.copyItem(at: fixture, to: source)
        let result = try await scanner.scan(root: root)
        #expect(result.complete)
        #expect(result.warnings.isEmpty)
        let tracks = try await store.queryTracks()
        #expect(tracks.count == 2)
        #expect(tracks.first { $0.id == original.id }.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path } == renamed.resolvingSymlinksInPath().path)
        #expect(tracks.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == source.resolvingSymlinksInPath().path }?.id != original.id)
        #expect(try await store.tags(for: original.id) == [tag])
        #expect(try await store.trackIDs(query: LibraryQuery(playlistID: playlist.id)) == [original.id])
    }

    @Test func failedRenameReadDefersReplacementWithoutLosingOriginal() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceRenameFailure-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try #require(Bundle.module.url(forResource: "tone", withExtension: "m4a", subdirectory: "Fixtures"))
        let source = root.appendingPathComponent("A.m4a")
        let renamed = root.appendingPathComponent("B.m4a")
        try FileManager.default.copyItem(at: fixture, to: source)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        _ = try await scanner.scan(root: root)
        let original = try #require(try await store.queryTracks().first)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let size = try #require(attributes[.size] as? Int)
        let modified = try #require(attributes[.modificationDate] as? Date)
        try FileManager.default.moveItem(at: source, to: renamed)
        // Keep the inexpensive identity/fingerprint intact but force decoding to fail.
        try Data(repeating: 0, count: size).write(to: renamed)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: renamed.path)
        try FileManager.default.copyItem(at: fixture, to: source)
        let result = try await scanner.scan(root: root)
        #expect(!result.warnings.isEmpty)
        #expect(try await store.trackCount() == 1)
        #expect(try await store.track(id: original.id)?.isAvailable == true)
        #expect(try await store.track(id: original.id)?.path == original.path)
    }

}
