import Foundation

public struct ScanResult: Sendable {
    public let discovered: Int
    public let updated: Int
    public let complete: Bool
    public let warnings: [String]
}

/// Discovery and metadata reads are staged outside the store actor. The complete
/// plan is published in one transaction, never a sequence of partial batches.
public actor LibraryScanner {
    private let store: LibraryStore
    private var running = false
    private var warningsByRoot: [String: [String: String]] = [:]
    public init(store: LibraryStore) { self.store = store }

    public func scan(root: URL, changes: FolderChangeBatch? = nil, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> ScanResult {
        guard !running else { throw LibraryError("A library scan is already running.") }
        running = true
        defer { running = false }
        try Task.checkCancellation()
        let root = root.standardizedFileURL
        try Self.validateRoot(root)
        let scope = ScanScope(root: root.path, changes: changes)
        let previous = try await store.scanRecords(root: root.path)
        let discovery = try ScanDiscovery.run(scope: scope, progress: progress)
        guard discovery.complete else {
            return ScanResult(discovered: discovery.files.count, updated: 0, complete: false, warnings: mergeWarnings(discovery.warnings, scope: scope, completed: false))
        }
        let candidates = try ScanDiscovery.includingIndexedAliases(discovery.files, previous: previous, scope: scope)
        let plan = ScanIdentityPlan.make(files: candidates, previous: previous)
        let staged = try await stage(plan)
        try Task.checkCancellation()
        try Self.validateRoot(root)
        if staged.unsafeRelocation {
            return ScanResult(discovered: plan.count, updated: 0, complete: false, warnings: mergeWarnings(staged.warnings, scope: scope, completed: false))
        }
        let seen = Set(plan.compactMap { $0.previous?.trackID }).union(staged.imports.map { $0.track.id })
        let removed = Set(previous.filter { $0.isAvailable && scope.contains($0.fingerprint.path) && !seen.contains($0.trackID) }.map(\.trackID))
        try await store.commitScan(root: root.path, imports: staged.imports, seenIDs: staged.unchanged, removedIDs: removed, full: scope.full)
        progress(plan.count)
        return ScanResult(discovered: plan.count, updated: staged.imports.count, complete: true, warnings: mergeWarnings(staged.warnings, scope: scope, completed: true))
    }

    private struct StagedScan {
        var imports: [ScannedTrack] = []
        var unchanged = Set<String>()
        var warnings: [String: String] = [:]
        var unsafeRelocation = false
    }

    private func stage(_ plan: [PlannedFile]) async throws -> StagedScan {
        var result = StagedScan()
        for item in plan {
            try Task.checkCancellation()
            let file = item.file
            if let old = item.previous, old.fingerprint == file.fingerprint {
                result.unchanged.insert(old.trackID)
                continue
            }
            do {
                let track = try await TrackMetadataReader.readTrack(at: file.url, id: item.id)
                // New URLs avoid enumerator resource caches hiding concurrent edits.
                let after = try URL(fileURLWithPath: file.url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard after.fileSize.map(Int64.init) == file.fingerprint.size,
                      after.contentModificationDate?.timeIntervalSince1970 == file.fingerprint.modified else {
                    throw LibraryError("The file is still changing; it will be retried.")
                }
                result.imports.append(ScannedTrack(track: track, fingerprint: file.fingerprint))
            } catch is CancellationError { throw CancellationError() }
            catch {
                if let old = item.previous {
                    result.unchanged.insert(old.trackID)
                    // A failed move can block a replacement or another move in a
                    // cycle. Keep the whole index snapshot until it can be resolved.
                    result.unsafeRelocation = result.unsafeRelocation || old.fingerprint.path != file.url.path
                }
                result.warnings[file.url.path] = "\(file.url.lastPathComponent): \(error.localizedDescription)"
            }
        }
        return result
    }

    private func mergeWarnings(_ warnings: [String: String], scope: ScanScope, completed: Bool) -> [String] {
        var current = warningsByRoot[scope.root] ?? [:]
        if completed { current = current.filter { !scope.contains($0.key) } }
        current.merge(warnings) { _, new in new }
        warningsByRoot[scope.root] = current
        return current.sorted { $0.key < $1.key }.map(\.value)
    }

    private static func validateRoot(_ root: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: root.path) else {
            throw LibraryError("The music folder is unavailable. Your library has been preserved.")
        }
    }
}
