import Foundation
import Testing
@testable import MusicCore

struct IncrementalScannerTests {
    private func fixture() throws -> URL {
        try #require(Bundle.module.url(forResource: "tone", withExtension: "m4a", subdirectory: "Fixtures"))
    }

    @Test func incrementalScanTouchesOnlyAffectedPathsAndRecoveryFindsMissedDeletes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MusicIncremental-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let a = root.appendingPathComponent("A.m4a"), b = root.appendingPathComponent("B.m4a"), c = root.appendingPathComponent("C.m4a")
        try FileManager.default.copyItem(at: fixture(), to: a)
        try FileManager.default.copyItem(at: fixture(), to: b)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        _ = try await scanner.scan(root: root)
        try FileManager.default.removeItem(at: b)
        try FileManager.default.copyItem(at: fixture(), to: c)
        let incremental = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [c.path, c.path]))
        #expect(incremental.discovered == 1)
        #expect(incremental.updated == 1)
        #expect(try await store.trackCount() == 3)
        let recovery = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [], requiresFullScan: true))
        #expect(recovery.discovered == 2)
        #expect(try await store.trackCount() == 2)
        try FileManager.default.removeItem(at: a)
        let deletion = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [a.path]))
        #expect(deletion.discovered == 0)
        #expect(deletion.complete, "\(deletion.warnings)")
        #expect(try await store.trackCount() == 1)
    }

    @Test func renameCyclesAndHistoricalDestinationsPreserveTrackIdentity() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MusicRenameCycles-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let a = root.appendingPathComponent("A.m4a"), b = root.appendingPathComponent("B.m4a"), staging = base.appendingPathComponent("swap.m4a")
        try FileManager.default.copyItem(at: fixture(), to: a)
        try FileManager.default.copyItem(at: fixture(), to: b)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        _ = try await scanner.scan(root: root)
        let original = try await store.queryTracks()
        let first = try #require(original.first { URL(fileURLWithPath: $0.path).lastPathComponent == "A.m4a" })
        let second = try #require(original.first { $0.id != first.id })
        let tag = try await store.createTag(name: "First")
        try await store.setTag(id: tag.id, trackIDs: [first.id], present: true)
        try FileManager.default.moveItem(at: a, to: staging)
        try FileManager.default.moveItem(at: b, to: a)
        try FileManager.default.moveItem(at: staging, to: b)
        let swapped = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [a.path, b.path]))
        #expect(swapped.complete)
        #expect(swapped.warnings.isEmpty)
        #expect(try await store.track(id: first.id).map { URL(fileURLWithPath: $0.path).lastPathComponent } == "B.m4a")
        #expect(try await store.track(id: second.id).map { URL(fileURLWithPath: $0.path).lastPathComponent } == "A.m4a")
        #expect(try await store.tags(for: first.id) == [tag])
        try FileManager.default.removeItem(at: a)
        _ = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [a.path]))
        #expect(try await store.track(id: second.id)?.isAvailable == false)
        try FileManager.default.moveItem(at: b, to: a)
        let reused = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [a.path, b.path]))
        #expect(reused.complete)
        #expect(reused.warnings.isEmpty)
        #expect(try await store.trackIDs() == [first.id])
        #expect(try await store.track(id: second.id)?.isAvailable == false)
        #expect(try await store.tags(for: first.id) == [tag])
    }

    @Test func scopesCollapseSubtreesAndRecoverFromOutsideRootEvents() {
        let scope = ScanScope(root: "/music", changes: FolderChangeBatch(paths: ["/music/album/a.m4a", "/music/album", "/music/album"]))
        #expect(scope.paths == ["/music/album"])
        #expect(scope.contains("/music/album/a.m4a"))
        #expect(!scope.contains("/music/album2/a.m4a"))
        #expect(ScanScope(root: "/music", changes: FolderChangeBatch(paths: ["/music2/a.m4a"])).full)
    }

    @Test func incrementalHardlinkKeepsIndexedPathAndSymlinkAncestorsStayExcluded() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MusicAliases-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let a = root.appendingPathComponent("A.m4a"), b = root.appendingPathComponent("B.m4a")
        try FileManager.default.copyItem(at: fixture(), to: a)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        _ = try await scanner.scan(root: root)
        let original = try #require(try await store.queryTracks().first)
        try FileManager.default.linkItem(at: a, to: b)
        _ = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [b.path]))
        #expect(try await store.trackIDs() == [original.id])
        #expect(try await store.track(id: original.id)?.path == original.path)
        let external = outside.appendingPathComponent("external.m4a")
        try FileManager.default.copyItem(at: fixture(), to: external)
        let link = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        _ = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [link.appendingPathComponent("external.m4a").path]))
        #expect(try await store.trackIDs() == [original.id])
    }

    @Test func incrementalWarningsRemainUntilTheirOwnPathsAreReconciled() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MusicScanWarnings-\(UUID().uuidString)")
        let root = base.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bad = root.appendingPathComponent("bad.m4a"), good = root.appendingPathComponent("good.m4a")
        try Data("Invalid media".utf8).write(to: bad)
        let store = try LibraryStore(url: base.appendingPathComponent("library.sqlite"))
        let scanner = LibraryScanner(store: store)
        let first = try await scanner.scan(root: root)
        #expect(first.warnings.count == 1)
        try FileManager.default.copyItem(at: fixture(), to: good)
        let next = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [good.path]))
        #expect(next.warnings == first.warnings)
        try FileManager.default.removeItem(at: bad)
        let removed = try await scanner.scan(root: root, changes: FolderChangeBatch(paths: [bad.path]))
        #expect(removed.warnings.isEmpty)
    }

}
