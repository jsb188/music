import Foundation

public struct TrackFileDeletionResult: Sendable {
    public var removedIDs: [String] = []
    public var removedPaths: [String] = []
    public var failures: [String] = []
}

/// File operations finish off the main actor before the caller removes library
/// records. A failed Trash operation never falls back to permanent deletion.
public enum TrackFileDeletion {
    public static func moveToTrash(records: [ScanRecord], root: URL) async throws -> TrackFileDeletionResult {
        try await Task.detached(priority: .userInitiated) {
            try moveToTrash(records: records, root: root) { url in
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }.value
    }

    static func moveToTrash(records: [ScanRecord], root: URL, trash: (URL) throws -> Void) throws -> TrackFileDeletionResult {
        let manager = FileManager.default
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        let attributes = try manager.attributesOfItem(atPath: root.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw LibraryError("The music folder is unavailable. No files were deleted.")
        }
        let prefix = root.path == "/" ? "/" : root.path + "/"
        var result = TrackFileDeletionResult(), seen = Set<String>()
        for record in records where seen.insert(record.trackID).inserted {
            let url = URL(fileURLWithPath: record.fingerprint.path).standardizedFileURL
            do {
                // The scanner excludes symlinks. Recheck containment and type in
                // case a folder or file was replaced since the last scan.
                let resolved = url.resolvingSymlinksInPath()
                guard resolved.path != root.path, resolved.path.hasPrefix(prefix),
                      ["mp3", "m4a"].contains(url.pathExtension.lowercased()) else {
                    throw LibraryError("This file is outside the selected music folder or is not a supported music file.")
                }
                let values: [FileAttributeKey: Any]?
                do { values = try manager.attributesOfItem(atPath: url.path) }
                catch {
                    let failure = error as NSError
                    guard failure.domain == NSCocoaErrorDomain,
                          [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) else { throw error }
                    // A disconnected volume is not evidence that the user
                    // deleted every remaining file in this batch.
                    let rootValues = try manager.attributesOfItem(atPath: root.path)
                    guard rootValues[.type] as? FileAttributeType == .typeDirectory else {
                        throw LibraryError("The music folder is unavailable.")
                    }
                    values = nil
                }
                if let values {
                    guard values[.type] as? FileAttributeType == .typeRegular else {
                        throw LibraryError("Only regular music files can be moved to the Trash.")
                    }
                    let identity = "\(values[.systemNumber] ?? ""):\(values[.systemFileNumber] ?? url.path)"
                    guard identity == record.fingerprint.fileIdentity else {
                        throw LibraryError("The file has changed since it was scanned. Rescan the library and try again.")
                    }
                    try trash(url)
                }
                // Already-missing files still need their library entry removed.
                result.removedIDs.append(record.trackID)
                result.removedPaths.append(record.fingerprint.path)
            } catch {
                result.failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return result
    }
}
