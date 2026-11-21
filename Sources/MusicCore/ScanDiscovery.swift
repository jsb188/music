import Foundation
import Darwin

/// Coalesced filesystem hints. A dropped stream, root change, or explicit request
/// forces full reconciliation; ordinary file/subtree changes stay incremental.
public struct FolderChangeBatch: Sendable {
    public var paths: [String]
    public var requiresFullScan: Bool
    public init(paths: [String] = [], requiresFullScan: Bool = false) {
        self.paths = paths; self.requiresFullScan = requiresFullScan
    }
}

struct ScanScope: Sendable {
    let root: String
    private let requestedRoot: String
    let paths: [String]
    let full: Bool

    init(root: String, changes: FolderChangeBatch?) {
        requestedRoot = root
        let canonicalRoot: String
        if let resolved = root.withCString({ realpath($0, nil) }) {
            canonicalRoot = String(cString: resolved)
            free(resolved)
        } else { canonicalRoot = root }
        self.root = canonicalRoot
        // FileManager enumeration resolves root aliases (/var -> /private/var),
        // while FSEvents or callers may use the original spelling. Normalize only
        // the root prefix; resolving a child would hide a forbidden symlink ancestor.
        let normalized = Set<String>((changes?.paths ?? []).map { path -> String in
            let path = URL(fileURLWithPath: path).standardizedFileURL.path
            return path == root || path.hasPrefix(root + "/") ? canonicalRoot + String(path.dropFirst(root.count)) : path
        })
        full = changes == nil || changes?.requiresFullScan == true || normalized.count > 512 ||
            normalized.contains { $0 == canonicalRoot || !$0.hasPrefix(canonicalRoot + "/") }
        if full { paths = [canonicalRoot] }
        else {
            var roots: [String] = []
            for path in normalized.sorted(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }) {
                if !roots.contains(where: { path.hasPrefix($0 + "/") }) { roots.append(path) }
            }
            paths = roots
        }
    }

    func contains(_ path: String) -> Bool {
        let path = path == requestedRoot || path.hasPrefix(requestedRoot + "/") ? root + String(path.dropFirst(requestedRoot.count)) : path
        return full || paths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}

struct DiscoveredFile: Sendable {
    let url: URL
    let fingerprint: FileFingerprint
}

struct ScanDiscovery {
    let files: [DiscoveredFile]
    let warnings: [String: String]
    let complete: Bool

    private static func hasExcludedAncestor(_ url: URL, root: String) throws -> Bool {
        guard url.path != root else { return false }
        var parent = url.deletingLastPathComponent()
        while parent.path != root && parent.path != "/" {
            let values = try parent.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey])
            if values.isSymbolicLink == true || values.isPackage == true { return true }
            parent.deleteLastPathComponent()
        }
        return false
    }

    /// A new hard link is an alias, not a rename, when the indexed pathname still
    /// owns that inode outside this event scope. Include only those matching paths
    /// so the planner can prefer existing identities without a whole-root stat scan.
    static func includingIndexedAliases(_ files: [DiscoveredFile], previous: [ScanRecord], scope: ScanScope) throws -> [DiscoveredFile] {
        guard !scope.full else { return files }
        let identities = Set(files.map { $0.fingerprint.fileIdentity })
        var result = files
        for old in previous where old.isAvailable && !scope.contains(old.fingerprint.path) && identities.contains(old.fingerprint.fileIdentity) {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: old.fingerprint.path)
            do {
                if try hasExcludedAncestor(url, root: scope.root) { continue }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let identity = "\(attributes[.systemNumber] ?? ""):\(attributes[.systemFileNumber] ?? url.path)"
                guard identity == old.fingerprint.fileIdentity else { continue }
                result.append(DiscoveredFile(url: url, fingerprint: FileFingerprint(path: url.path, fileIdentity: identity, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0)))
            } catch {
                let failure = error as NSError
                if !(failure.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)) { throw error }
            }
        }
        return result
    }

    static func run(scope: ScanScope, progress: @Sendable (Int) -> Void) throws -> ScanDiscovery {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        var files: [DiscoveredFile] = []
        var warnings: [String: String] = [:]
        var complete = true
        func issue(_ url: URL, _ error: Error) {
            complete = false
            warnings[url.path] = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
        func isHidden(_ path: String) -> Bool {
            guard path.hasPrefix(scope.root + "/") else { return false }
            return path.dropFirst(scope.root.count + 1).split(separator: "/").contains { $0.hasPrefix(".") }
        }
        func append(_ url: URL, resources: URLResourceValues) throws {
            guard resources.isRegularFile == true, resources.isSymbolicLink != true,
                  ["mp3", "m4a"].contains(url.pathExtension.lowercased()), !isHidden(url.path) else { return }
            let attributes = try manager.attributesOfItem(atPath: url.path)
            let identity = "\(attributes[.systemNumber] ?? ""):\(attributes[.systemFileNumber] ?? url.path)"
            let fingerprint = FileFingerprint(path: url.path, fileIdentity: identity, size: Int64(resources.fileSize ?? 0), modified: resources.contentModificationDate?.timeIntervalSince1970 ?? 0)
            files.append(DiscoveredFile(url: url, fingerprint: fingerprint))
            if files.count.isMultiple(of: 64) { progress(files.count) }
        }
        for path in scope.paths {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path)
            if isHidden(path) { continue }
            do {
                if try hasExcludedAncestor(url, root: scope.root) { continue }
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, values.isPackage != true else { continue }
                if values.isDirectory == true {
                    guard let enumerator = manager.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                        issue(url, error); return true
                    }) else { throw LibraryError("Unable to enumerate the music folder.") }
                    while let child = enumerator.nextObject() as? URL {
                        try Task.checkCancellation()
                        do {
                            let resources = try child.resourceValues(forKeys: keys)
                            if resources.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                            try append(child, resources: resources)
                        } catch { issue(child, error) }
                    }
                } else { try append(url, resources: values) }
            } catch is CancellationError { throw CancellationError() }
            catch {
                let failure = error as NSError
                // Deleted paths are valid events; permission/enumeration failures
                // are not evidence of deletion and must never publish removals.
                if !(failure.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)) {
                    issue(url, error)
                }
            }
        }
        return ScanDiscovery(files: files.sorted { $0.url.path < $1.url.path }, warnings: warnings, complete: complete)
    }
}
