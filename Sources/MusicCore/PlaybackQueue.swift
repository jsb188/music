import Foundation

public enum ShuffleMode: String, CaseIterable, Sendable { case off, tracks, albums }
public enum RepeatMode: String, CaseIterable, Sendable { case off, all, one }

/// Keeps duplicate occurrences and their positions distinct when queue entries
/// are removed. The same mapping updates the audible and decoded timelines.
struct PlaybackQueueRemoval {
    let tracks: [Track]
    let newIndices: [Int?]
    var removedTracks: Bool { tracks.count != newIndices.count }

    init(tracks: [Track], removingIDs ids: Set<String>) {
        var retained: [Track] = []
        var indices: [Int?] = []
        retained.reserveCapacity(tracks.count)
        indices.reserveCapacity(tracks.count)
        for track in tracks {
            if ids.contains(track.id) { indices.append(nil) }
            else {
                indices.append(retained.count)
                retained.append(track)
            }
        }
        self.tracks = retained
        newIndices = indices
    }
}

/// Queue order is independent of playlist membership and saved playlist order.
public enum QueueOrdering {
    public static func shuffled(_ tracks: [Track], mode: ShuffleMode, startingWith selectedID: String? = nil) -> [Track] {
        switch mode {
        case .off: return tracks
        case .tracks:
            var result = tracks.shuffled()
            if let selectedID, let index = result.firstIndex(where: { $0.id == selectedID }) {
                result.insert(result.remove(at: index), at: 0)
            }
            return result
        case .albums:
            let groups = Dictionary(grouping: tracks) { track in
                track.album.isEmpty ? "track:\(track.id)" : "\(track.albumArtist.isEmpty ? track.artist : track.albumArtist)\u{0}\(track.album)"
            }
            var keys = groups.keys.shuffled()
            if let selectedID, let index = keys.firstIndex(where: { key in groups[key, default: []].contains(where: { $0.id == selectedID }) }) {
                keys.insert(keys.remove(at: index), at: 0)
            }
            return keys.flatMap { key in
                groups[key, default: []].sorted {
                    if $0.discNumber != $1.discNumber { return $0.discNumber < $1.discNumber }
                    if $0.trackNumber != $1.trackNumber { return $0.trackNumber < $1.trackNumber }
                    return $0.path.localizedStandardCompare($1.path) == .orderedAscending
                }
            }
        }
    }
}

