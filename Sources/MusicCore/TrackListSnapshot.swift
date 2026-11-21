import Foundation

/// A coherent ID snapshot with a bounded metadata cache. UI rows are never resolved
/// against a later query's offsets, even while scanning changes the database.
public struct TrackListSnapshot {
    public static let pageSize = 128
    public static let pageLimit = 8
    public let ids: [String]
    public let query: LibraryQuery?
    public let artworkEnabled: Bool
    public let positions: [String: Int]
    public private(set) var pages: [Int: [Track]] = [:]
    private var pageOrder: [Int] = []
    public var count: Int { ids.count }

    public init(ids: [String] = [], query: LibraryQuery? = nil, artworkEnabled: Bool = true, pages: [Int: [Track]] = [:], positions: [String: Int] = [:]) {
        self.ids = ids
        self.query = query
        self.artworkEnabled = artworkEnabled
        self.positions = positions
        for page in pages.keys.sorted() { _ = store(pages[page] ?? [], on: page) }
    }

    @discardableResult
    public mutating func store(_ tracks: [Track], on page: Int) -> Bool {
        guard page >= 0, page <= ids.count / Self.pageSize else { return false }
        let start = page * Self.pageSize
        let end = min(ids.count, start + Self.pageSize)
        guard start < end, tracks.map(\.id) == Array(ids[start..<end]) else { return false }
        pages[page] = tracks
        pageOrder.removeAll { $0 == page }
        pageOrder.append(page)
        while pageOrder.count > Self.pageLimit { pages.removeValue(forKey: pageOrder.removeFirst()) }
        return true
    }

    public func track(at row: Int) -> Track? { Self.track(at: row, in: pages) }

    public static func track(at row: Int, in pages: [Int: [Track]]) -> Track? {
        guard row >= 0, let tracks = pages[row / pageSize], tracks.indices.contains(row % pageSize) else { return nil }
        return tracks[row % pageSize]
    }

    public func selectedIDs(at rows: IndexSet) -> [String] {
        rows.compactMap { ids.indices.contains($0) ? ids[$0] : nil }
    }

    /// Keyboard playback follows the displayed IDs, including rows whose
    /// metadata has not been paged in, rather than an earlier playback queue.
    public func playbackNeighbor(of currentID: String?, movingForward: Bool, repeatAll: Bool) -> String? {
        guard let currentID, let index = ids.firstIndex(of: currentID) else { return ids.first }
        if !movingForward { return ids[max(0, index - 1)] }
        if index + 1 < ids.count { return ids[index + 1] }
        return repeatAll ? ids.first : nil
    }

    public static func neededPages(top: Int, visibleRows: Int, count: Int) -> Set<Int> {
        guard count > 0 else { return [] }
        let top = max(0, min(top, count - 1))
        let first = top / pageSize
        let remaining = count - 1 - top
        let last = (top + min(remaining, max(0, visibleRows))) / pageSize
        return Set(first...min(last, first + 3))
    }
}

/// Pure viewport anchoring: retain the same top track after a refresh, clamping
/// safely when rows disappear; changing the query starts at row zero.
public struct TrackListViewport: Equatable {
    public let oldTop: Int
    public let top: Int
    public let visibleRows: Int

    public init(oldTop: Int, visibleRows: Int, previousIDs: [String], newIndices: [String: Int], count: Int, sameQuery: Bool) {
        self.oldTop = max(0, oldTop)
        self.visibleRows = max(1, visibleRows)
        let anchor = previousIDs.indices.contains(self.oldTop) ? newIndices[previousIDs[self.oldTop]] : nil
        self.top = sameQuery ? max(0, min(anchor ?? self.oldTop, max(0, count - self.visibleRows))) : 0
    }
}
