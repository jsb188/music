import Foundation

public struct Track: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var path: String
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String
    public var trackNumber: Int
    public var trackTotal: Int
    public var discNumber: Int
    public var discTotal: Int
    public var duration: Double
    public var addedAt: Date?
    public var isAvailable: Bool
    public init(id: String, path: String, title: String, artist: String = "", album: String = "", albumArtist: String = "", trackNumber: Int = 0, trackTotal: Int = 0, discNumber: Int = 0, discTotal: Int = 0, duration: Double = 0, isAvailable: Bool = true, addedAt: Date? = nil) {
        self.id = id; self.path = path; self.title = title; self.artist = artist
        self.album = album; self.albumArtist = albumArtist; self.trackNumber = trackNumber
        self.trackTotal = trackTotal; self.discNumber = discNumber; self.discTotal = discTotal
        self.duration = duration; self.isAvailable = isAvailable; self.addedAt = addedAt
    }
}

public struct Tag: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }

    /// Shared by live text entry and persistence so pasted names follow the same rules.
    public static func normalizedName(_ input: String) -> String {
        var result = ""
        for character in input.precomposedStringWithCanonicalMapping {
            if character.isWhitespace || character == "-" {
                result.append("_")
            } else if character == "_" {
                result.append(character)
            } else if (character.isLetter || character.isNumber) && character.unicodeScalars.allSatisfy({ scalar in
                // Keep accents attached to letters, but not emoji variation
                // selectors or enclosing keycap marks attached to digits.
                guard !(0xFE00...0xFE0F).contains(scalar.value),
                      !(0xE0100...0xE01EF).contains(scalar.value) else { return false }
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark:
                    return true
                default:
                    return false
                }
            }) {
                result.append(character)
            }
        }
        return result
    }
}

public struct Playlist: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var tagIDs: [String]
    public var matchAll: Bool
    public init(id: String, name: String, tagIDs: [String] = [], matchAll: Bool = false) {
        self.id = id; self.name = name; self.tagIDs = tagIDs; self.matchAll = matchAll
    }
}

public enum SearchScope: String, CaseIterable, Sendable { case all, title, album, artist }

public struct LibraryQuery: Equatable, Sendable {
    public var search: String
    public var searchScope: SearchScope
    public var playlistID: String?
    public var tagID: String?
    public var sort: TrackSort
    public var ascending: Bool
    /// nil is the ordinary library; an empty array is an empty Most played view.
    /// IDs remain the membership filter even when the user sorts a table column.
    public var mostPlayedIDs: [String]?
    /// Navigation identity survives sorting another column in Recently added.
    public var isRecentlyAdded: Bool
    public init(search: String = "", searchScope: SearchScope = .all, playlistID: String? = nil, tagID: String? = nil, sort: TrackSort? = nil, ascending: Bool = true, mostPlayedIDs: [String]? = nil, isRecentlyAdded: Bool? = nil) {
        self.search = search; self.searchScope = searchScope; self.playlistID = playlistID; self.tagID = tagID; self.ascending = ascending; self.mostPlayedIDs = mostPlayedIDs
        // Collections open in their track position order unless a column sort is requested.
        self.sort = sort ?? (playlistID != nil ? .playlist : tagID != nil ? .position : .title)
        self.isRecentlyAdded = isRecentlyAdded ?? (self.sort == .added)
    }

    public var isAlbumSearch: Bool {
        searchScope == .album && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Live ranking membership can change without navigating to a different view.
    /// Use only for preserving selection/scroll position; stale reads must still
    /// compare the complete query, including its ranked membership snapshot.
    public func isSameView(as other: LibraryQuery?) -> Bool {
        guard let other else { return false }
        return search == other.search && searchScope == other.searchScope && playlistID == other.playlistID && tagID == other.tagID &&
            sort == other.sort && ascending == other.ascending && isRecentlyAdded == other.isRecentlyAdded &&
            (mostPlayedIDs == nil) == (other.mostPlayedIDs == nil)
    }
}

public enum TrackSort: String, CaseIterable, Sendable { case title, artist, album, duration, playlist, added, mostPlayed, position }

/// IDs follow the displayed sort; positions refer to the complete unsearched view.
public struct TrackOrderSnapshot: Equatable, Sendable {
    public let ids: [String]
    public let positions: [String: Int]

    public init(ids: [String] = [], positions: [String: Int] = [:]) {
        self.ids = ids
        self.positions = positions
    }
}

/// Abbreviate large positions for display without rounding or changing their sort value.
public func playlistPositionLabel(_ position: Int) -> String {
    guard position > 0 else { return "" }
    let digits = String(position)
    guard position >= 10_000 else { return digits }
    return "\(digits.prefix(1)).\(digits.suffix(2))"
}

public func timeLabel(_ time: Double) -> String {
    // Converting an out-of-range finite Double to Int traps. Metadata and public
    // callers can supply extreme values, so clamp before conversion.
    let seconds = time.isFinite ? Int(min(max(0, time), Double(Int.max).nextDown)) : 0
    return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
}
