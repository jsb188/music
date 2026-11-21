import Foundation
import AVFoundation
import ImageIO
import Darwin

public struct MetadataEdit: Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String
    public var trackNumber: Int
    public var trackTotal: Int
    public var discNumber: Int
    public var discTotal: Int
    /// nil preserves existing artwork; empty data removes it; otherwise JPEG or PNG.
    public var artwork: Data?

    public init(track: Track) {
        title = track.title; artist = track.artist; album = track.album; albumArtist = track.albumArtist
        trackNumber = track.trackNumber; trackTotal = track.trackTotal
        discNumber = track.discNumber; discTotal = track.discTotal; artwork = nil
    }
}

/// Removes one leading track-number prefix without changing the remaining title.
public struct TrackTitleCleanup: Equatable, Sendable {
    public let title: String
    public let trackNumber: Int?

    public init?(title: String) {
        let digits = title.prefix { character in
            guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
            return (48...57).contains(scalar.value)
        }
        guard !digits.isEmpty else { return nil }
        var remainder = title.dropFirst(digits.count)
        if remainder.first == "." { remainder = remainder.dropFirst() }
        guard remainder.first?.isWhitespace == true else { return nil }
        remainder = remainder.drop(while: \.isWhitespace)
        if remainder.first == "-" {
            remainder = remainder.dropFirst().drop(while: \.isWhitespace)
        }
        guard !remainder.isEmpty else { return nil }
        self.title = String(remainder)
        trackNumber = Int(digits).flatMap { (1...65535).contains($0) ? $0 : nil }
    }
}

/// A shared batch edit. Nil leaves each track's own value intact; empty text or
/// zero explicitly clears a field. Artwork follows MetadataEdit's nil/empty rule.
public struct MetadataChanges: Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var albumArtist: String?
    public var trackNumber: Int?
    /// Used only when the freshly read file has no track number and no explicit
    /// trackNumber change was supplied. Existing numbering always wins.
    public var inferredTrackNumber: Int?
    public var trackTotal: Int?
    public var discNumber: Int?
    public var discTotal: Int?
    public var artwork: Data?

    public init() {}

    public var isEmpty: Bool {
        title == nil && artist == nil && album == nil && albumArtist == nil &&
        trackNumber == nil && inferredTrackNumber == nil && trackTotal == nil && discNumber == nil && discTotal == nil && artwork == nil
    }

    /// Non-nil overrides win, including explicit empty text, zero, or artwork removal.
    public func merging(_ overrides: MetadataChanges) -> MetadataChanges {
        var result = self
        result.title = overrides.title ?? title
        result.artist = overrides.artist ?? artist
        result.album = overrides.album ?? album
        result.albumArtist = overrides.albumArtist ?? albumArtist
        result.trackNumber = overrides.trackNumber ?? trackNumber
        result.inferredTrackNumber = overrides.inferredTrackNumber ?? inferredTrackNumber
        result.trackTotal = overrides.trackTotal ?? trackTotal
        result.discNumber = overrides.discNumber ?? discNumber
        result.discTotal = overrides.discTotal ?? discTotal
        result.artwork = overrides.artwork ?? artwork
        return result
    }

    public func applying(to track: Track) -> MetadataEdit {
        var edit = MetadataEdit(track: track)
        if let title { edit.title = title }
        if let artist { edit.artist = artist }
        if let album { edit.album = album }
        if let albumArtist { edit.albumArtist = albumArtist }
        if let trackNumber { edit.trackNumber = trackNumber }
        else if track.trackNumber == 0, let inferredTrackNumber { edit.trackNumber = inferredTrackNumber }
        if let trackTotal { edit.trackTotal = trackTotal }
        if let discNumber { edit.discNumber = discNumber }
        if let discTotal { edit.discTotal = discTotal }
        edit.artwork = artwork
        return edit
    }
}

public struct MetadataBatchFailure: Sendable {
    public let path: String
    public let message: String
}

public struct MetadataBatchResult: Sendable {
    public fileprivate(set) var successfulPaths: [String] = []
    public fileprivate(set) var failures: [MetadataBatchFailure] = []
    public fileprivate(set) var cancelled = false
}

public enum MetadataError: LocalizedError {
    case unsupported(String), malformed, changedDuringEdit, invalidValue, validationFailed
    public var errorDescription: String? {
        switch self {
        case .unsupported(let detail): return "This file cannot be safely edited: \(detail). The original was not changed."
        case .malformed: return "The metadata structure is damaged. The original was not changed."
        case .changedDuringEdit: return "Another application changed this file during editing. Reload it and try again."
        case .invalidValue: return "Track and disc numbers must be between 0 and 65,535; totals must not be smaller than their numbers. Artwork must be a JPEG or PNG smaller than 20 MB."
        case .validationFailed: return "The edited file did not pass validation. The original was not changed."
        }
    }
}

/// Streams into an isolated sibling file, validates audio payload equality and decoder readability,
/// then atomically replaces the original. No encoding or export session is involved.
public enum MetadataEditor {
    private static let writer = MetadataWriter()
    public static func write(url: URL, edit: MetadataEdit) async throws {
        try await writer.write(url: url, request: .values(edit))
    }

    /// Writes serially through the same validated atomic replacement used for a
    /// single file. A failed file does not prevent later files from being saved.
    /// Cancellation retains completed results and leaves remaining files alone.
    public static func write(tracks: [Track], changes: MetadataChanges,
                             perTrackChanges: [String: MetadataChanges] = [:],
                             progress: @Sendable (Int) -> Void = { _ in }) async -> MetadataBatchResult {
        var result = MetadataBatchResult()
        guard !changes.isEmpty || perTrackChanges.values.contains(where: { !$0.isEmpty }) else { return result }
        for (index, track) in tracks.enumerated() {
            if Task.isCancelled { result.cancelled = true; break }
            let resolved = (perTrackChanges[track.id] ?? MetadataChanges()).merging(changes)
            guard !resolved.isEmpty else {
                progress(index + 1)
                continue
            }
            do {
                try await writer.write(url: URL(fileURLWithPath: track.path), request: .changes(resolved))
                result.successfulPaths.append(track.path)
            } catch is CancellationError {
                result.cancelled = true
                break
            } catch {
                result.failures.append(MetadataBatchFailure(path: track.path, message: error.localizedDescription))
            }
            progress(index + 1)
        }
        return result
    }
}

private actor MetadataWriter {
    enum Request: Sendable {
        case values(MetadataEdit)
        case changes(MetadataChanges)
    }

    func write(url: URL, request: Request) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let before = try fingerprint(url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw MetadataError.unsupported("only regular files are supported")
        }
        let ext = url.pathExtension.lowercased()
        guard ["mp3", "m4a"].contains(ext) else { throw MetadataError.unsupported("use MP3 or M4A") }
        let edit: MetadataEdit
        switch request {
        case .values(let values): edit = values
        case .changes(let changes):
            // Resolve omitted fields inside the fingerprint-protected write.
            // A stale selection or retry must not restore earlier file values.
            var current = try await TrackMetadataReader.readTrack(at: url, id: "", useFilenameAsTitle: false)
            if ext == "mp3" { current = try ID3Editor.readTrackMetadata(at: url, track: current) }
            edit = changes.applying(to: current)
        }
        try validate(edit)
        // MP3 duration estimates can shift when the ID3 tag changes size, even
        // with identical audio bytes. Compare precise timings on both files.
        let timingOptions = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        let originalAsset = AVURLAsset(url: url, options: timingOptions)
        let originalDuration = try await originalAsset.load(.duration).seconds
        guard originalDuration.isFinite, originalDuration > 0,
              try await originalAsset.load(.isPlayable) else { throw MetadataError.validationFailed }
        let staged = url.deletingLastPathComponent().appendingPathComponent(".cadence-\(UUID().uuidString).\(ext)")
        defer { try? fm.removeItem(at: staged) }
        try Task.checkCancellation()
        let descriptor = Darwin.open(staged.path, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        Darwin.close(descriptor)
        let sourceDigest = ext == "mp3"
            ? try ID3Editor.write(from: url, to: staged, edit: edit)
            : try MP4Editor.write(from: url, to: staged, edit: edit)
        let stagedDigest = try MetadataIO.audioDigest(staged, mp3: ext == "mp3")
        guard sourceDigest == stagedDigest else { throw MetadataError.validationFailed }
        let asset = AVURLAsset(url: staged, options: timingOptions)
        let duration = try await asset.load(.duration).seconds
        guard try await asset.load(.isPlayable), duration.isFinite, duration > 0,
              abs(duration - originalDuration) < 0.05 else { throw MetadataError.validationFailed }
        try Task.checkCancellation()
        // Copy permissions, ACLs and xattrs without making another data copy.
        guard copyfile(url.path, staged.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // Metadata edits must invalidate the file-version-based artwork cache,
        // including equal-length edits whose source modification time is preserved.
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: staged.path)
        guard try fingerprint(url) == before else { throw MetadataError.changedDuringEdit }
        let handle = try FileHandle(forWritingTo: staged)
        try handle.synchronize(); try handle.close()
        // rename on the same filesystem atomically replaces the file; the staged file retains
        // permissions and extended attributes. A live decoder can finish its old open inode.
        guard Darwin.rename(staged.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func fingerprint(_ url: URL) throws -> String {
        let a = try FileManager.default.attributesOfItem(atPath: url.path)
        return "\(a[.systemFileNumber] ?? "")|\(a[.size] ?? "")|\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    private func validate(_ edit: MetadataEdit) throws {
        let values = [edit.trackNumber, edit.trackTotal, edit.discNumber, edit.discTotal]
        guard values.allSatisfy({ (0...65535).contains($0) }),
              edit.trackTotal == 0 || edit.trackTotal >= edit.trackNumber,
              edit.discTotal == 0 || edit.discTotal >= edit.discNumber,
              [edit.title, edit.artist, edit.album, edit.albumArtist].allSatisfy({ $0.utf8.count < 1_000_000 && !$0.contains("\0") }) else { throw MetadataError.invalidValue }
        if let art = edit.artwork, !art.isEmpty {
            guard art.count <= 20 * 1024 * 1024, let source = CGImageSourceCreateWithData(art as CFData, nil),
                  let type = CGImageSourceGetType(source) as String?,
                  type == "public.jpeg" || type == "public.png" else { throw MetadataError.invalidValue }
        }
    }
}

