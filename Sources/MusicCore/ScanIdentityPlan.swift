import Foundation

struct PlannedFile: Sendable {
    let file: DiscoveredFile
    let previous: ScanRecord?
    var id: String { previous?.trackID ?? newID }
    private let newID: String
    init(file: DiscoveredFile, previous: ScanRecord?) {
        self.file = file; self.previous = previous; newID = UUID().uuidString
    }
}

/// Identity wins over pathname, including swaps and destinations occupied by
/// historical rows. Path fallback only applies to active unclaimed records, so
/// atomic tag replacements keep membership but new files do not inherit ghosts.
enum ScanIdentityPlan {
    static func make(files: [DiscoveredFile], previous: [ScanRecord]) -> [PlannedFile] {
        let byIdentity = Dictionary(grouping: previous, by: { $0.fingerprint.fileIdentity })
        let byPath = Dictionary(previous.filter(\.isAvailable).map { ($0.fingerprint.path, $0) }, uniquingKeysWith: { first, _ in first })
        var assigned: [String: ScanRecord] = [:]
        var claimed = Set<String>()
        var keptIdentities = Set<String>()
        // Prefer an already indexed pathname when two hard links share an inode.
        let ordered = files.sorted { left, right in
            let leftKnown = byPath[left.url.path]?.fingerprint.fileIdentity == left.fingerprint.fileIdentity
            let rightKnown = byPath[right.url.path]?.fingerprint.fileIdentity == right.fingerprint.fileIdentity
            return leftKnown != rightKnown ? leftKnown : left.url.path < right.url.path
        }.filter { keptIdentities.insert($0.fingerprint.fileIdentity).inserted }
        func identityMatch(_ file: DiscoveredFile, active: Bool) -> ScanRecord? {
            let fingerprint = file.fingerprint
            let matches = byIdentity[fingerprint.fileIdentity]?.filter {
                $0.isAvailable == active && !claimed.contains($0.trackID) &&
                $0.fingerprint.size == fingerprint.size && $0.fingerprint.modified == fingerprint.modified
            } ?? []
            return matches.first { $0.fingerprint.path == file.url.path } ?? matches.first
        }
        for file in ordered {
            if let old = identityMatch(file, active: true) {
                assigned[file.url.path] = old
                claimed.insert(old.trackID)
            }
        }
        for file in ordered where assigned[file.url.path] == nil {
            if let old = byPath[file.url.path], claimed.insert(old.trackID).inserted { assigned[file.url.path] = old }
        }
        // Inode reuse in dormant history must not steal an active same-path record.
        for file in ordered where assigned[file.url.path] == nil {
            if let old = identityMatch(file, active: false) {
                assigned[file.url.path] = old
                claimed.insert(old.trackID)
            }
        }
        return ordered.map { PlannedFile(file: $0, previous: assigned[$0.url.path]) }
    }
}
