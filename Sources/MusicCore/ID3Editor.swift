import Foundation
import CryptoKit

// ID3v2.2/v2.3/v2.4 retain unknown frames and their encoding. Exotic tag-level unsynchronization,
// extended headers and footers are rejected rather than partially interpreted.
enum ID3Editor {
    private static let legacyFrameIDs = [
        "TIT2": "TT2", "TPE1": "TP1", "TALB": "TAL", "TPE2": "TP2",
        "TRCK": "TRK", "TPOS": "TPA", "APIC": "PIC"
    ]
    private static let modernFrameIDs = Dictionary(uniqueKeysWithValues: legacyFrameIDs.map { ($0.value, $0.key) })

    private static func frameID(_ id: String, version: UInt8) -> String {
        version == 2 ? legacyFrameIDs[id] ?? id : id
    }

    static func audioOffset(_ handle: FileHandle) throws -> UInt64 {
        try handle.seek(toOffset: 0)
        let header = try handle.read(upToCount: 10) ?? Data()
        guard header.count >= 3, header.prefix(3) == Data("ID3".utf8) else { return 0 }
        guard header.count == 10 else { throw MetadataError.malformed }
        let version = header[3], flags = header[5]
        guard [2, 3, 4].contains(version) else { throw MetadataError.unsupported("ID3v2.\(version) tags") }
        guard header[4] == 0 else { throw MetadataError.unsupported("ID3v2.\(version) revision \(header[4])") }
        guard flags & 0x80 == 0 else { throw MetadataError.unsupported("unsynchronized ID3 tags") }
        if version == 2 {
            guard flags & 0x40 == 0 else { throw MetadataError.unsupported("compressed ID3v2.2 tags") }
            guard flags & 0x3F == 0 else { throw MetadataError.unsupported("reserved ID3v2.2 header flags") }
        } else {
            guard flags & 0x40 == 0 else { throw MetadataError.unsupported("ID3 extended headers") }
            guard flags & 0x20 == 0 else { throw MetadataError.unsupported("experimental ID3 tags") }
            if version == 4 {
                guard flags & 0x10 == 0 else { throw MetadataError.unsupported("ID3 footers") }
            }
            let reservedMask: UInt8 = version == 4 ? 0x0F : 0x1F
            guard flags & reservedMask == 0 else { throw MetadataError.unsupported("reserved ID3v2.\(version) header flags") }
        }
        let size = try header.number(6, syncSafe: true)
        guard size <= MetadataIO.limit else { throw MetadataError.unsupported("metadata exceeds 64 MB") }
        return size + 10
    }

    static func tag(_ old: Data, version: UInt8, edit: MetadataEdit) throws -> Data {
        let replacements = Set((["TIT2", "TPE1", "TALB", "TPE2", "TRCK", "TPOS"] + (edit.artwork == nil ? [] : ["APIC"]))
            .map { frameID($0, version: version) })
        var frames = Data()
        try forEachFrame(in: old, version: version) { identifier, range in
            let readOnlyMask: UInt8 = version == 4 ? 0x10 : 0x20
            if version != 2, replacements.contains(identifier), old[range.lowerBound + 8] & readOnlyMask != 0 {
                throw MetadataError.unsupported("a metadata frame is marked read-only")
            }
            if !replacements.contains(identifier) { frames.append(old.slice(range)) }
        }
        func frame(_ id: String, _ value: Data) throws {
            guard version != 2 || value.count <= 0xFFFFFF else {
                throw MetadataError.unsupported("an ID3v2.2 frame exceeds its 24-bit size limit")
            }
            frames.append(Data(frameID(id, version: version).utf8))
            frames.append(.number(UInt64(value.count), count: version == 2 ? 3 : 4, syncSafe: version == 4))
            if version != 2 { frames.append(contentsOf: [0, 0]) }
            frames.append(value)
        }
        func text(_ id: String, _ value: String) throws {
            guard !value.isEmpty else { return }
            if version == 2 && (id == "TRCK" || id == "TPOS") {
                // Legacy numbering fields are specified as ISO-8859-1; these
                // values contain only decimal digits and an optional slash.
                try frame(id, Data([0]) + Data(value.utf8))
            } else if version == 4 { try frame(id, Data([3]) + Data(value.utf8)) }
            else { try frame(id, Data([1]) + (value.data(using: .utf16) ?? Data())) }
        }
        try text("TIT2", edit.title); try text("TPE1", edit.artist)
        try text("TALB", edit.album); try text("TPE2", edit.albumArtist)
        try text("TRCK", position(edit.trackNumber, edit.trackTotal)); try text("TPOS", position(edit.discNumber, edit.discTotal))
        if let art = edit.artwork, !art.isEmpty {
            let isPNG = art.starts(with: [0x89, 0x50, 0x4e, 0x47])
            if version == 2 {
                let format = isPNG ? "PNG" : "JPG"
                try frame("APIC", Data([0]) + Data(format.utf8) + Data([3, 0]) + art)
            } else {
                let mime = isPNG ? "image/png" : "image/jpeg"
                try frame("APIC", Data([0]) + Data(mime.utf8) + Data([0, 3, 0]) + art)
            }
        }
        frames.append(Data(repeating: 0, count: 1024))
        guard frames.count <= MetadataIO.limit else { throw MetadataError.unsupported("metadata exceeds 64 MB") }
        return Data("ID3".utf8) + Data([version, 0, 0]) + .number(UInt64(frames.count), syncSafe: true) + frames
    }

    /// AVFoundation can expose common text while returning no ID3 metadata at
    /// all for some artwork-bearing files. Read editable fields directly so a
    /// batch change never turns an incomplete metadata result into empty tags.
    static func readTrackMetadata(at url: URL, track: Track) throws -> Track {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        let length = try input.seekToEnd()
        let offset = try audioOffset(input)
        guard offset <= length else { throw MetadataError.malformed }
        guard offset > 0 else { return track }
        let header = try MetadataIO.read(input, at: 0, count: 10)
        let body = try MetadataIO.read(input, at: 10, count: Int(offset - 10))
        var result = track
        let textIDs = Set(["TIT2", "TPE1", "TALB", "TPE2", "TRCK", "TPOS"])
        var seen = Set<String>()
        let version = header[3], frameHeaderSize = version == 2 ? 6 : 10
        try forEachFrame(in: body, version: version) { identifier, range in
            let id = version == 2 ? modernFrameIDs[identifier] ?? identifier : identifier
            guard textIDs.contains(id) else { return }
            guard seen.insert(id).inserted, version == 2 || body[range.lowerBound + 9] == 0 else {
                throw MetadataError.unsupported("duplicate or encoded metadata frames")
            }
            let value = try decodeText(body.slice((range.lowerBound + frameHeaderSize)..<range.upperBound), version: version)
            switch id {
            case "TIT2": result.title = value
            case "TPE1": result.artist = value
            case "TALB": result.album = value
            case "TPE2": result.albumArtist = value
            case "TRCK": (result.trackNumber, result.trackTotal) = try numbers(value)
            case "TPOS": (result.discNumber, result.discTotal) = try numbers(value)
            default: break
            }
        }
        return result
    }

    private static func decodeText(_ data: Data, version: UInt8) throws -> String {
        // Some taggers emit empty placeholder frames. Their boundaries are still valid.
        guard let encoding = data.first else { return "" }
        guard version != 2 || encoding <= 1 else {
            throw MetadataError.unsupported("ID3v2.2 text encoding \(encoding)")
        }
        let bytes = Data(data.dropFirst())
        if bytes.isEmpty { return "" }
        let format: String.Encoding
        switch encoding {
        case 0: format = .isoLatin1
        case 1:
            guard bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) else {
                throw MetadataError.unsupported("UTF-16 metadata without a byte-order mark")
            }
            format = .utf16
        case 2: format = .utf16BigEndian
        case 3: format = .utf8
        default: throw MetadataError.unsupported("unknown text encoding")
        }
        guard var value = String(data: bytes, encoding: format) else { throw MetadataError.malformed }
        while value.last == "\0" { value.removeLast() }
        return value
    }

    private static func numbers(_ value: String) throws -> (Int, Int) {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw MetadataError.unsupported("invalid track or disc numbering") }
        func number(_ text: Substring) throws -> Int {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return 0 }
            guard let value = Int(text) else { throw MetadataError.unsupported("invalid track or disc numbering") }
            return value
        }
        return (try number(parts.first ?? ""), parts.count == 2 ? try number(parts[1]) : 0)
    }

    private static func forEachFrame(in data: Data, version: UInt8,
                                     _ visit: (String, Range<Int>) throws -> Void) throws {
        guard [2, 3, 4].contains(version) else { throw MetadataError.unsupported("ID3v2.\(version) tags") }
        let identifierSize = version == 2 ? 3 : 4
        let sizeBytes = version == 2 ? 3 : 4
        let headerSize = version == 2 ? 6 : 10
        var cursor = 0
        while cursor < data.count {
            if data[cursor] == 0 {
                guard data[cursor...].allSatisfy({ $0 == 0 }) else { throw MetadataError.malformed }
                break
            }
            guard cursor + headerSize <= data.count else { throw MetadataError.malformed }
            let bytes = data.slice(cursor..<(cursor + identifierSize))
            // Older taggers wrote CM1 + NUL inside otherwise ordinary v2.3
            // frame headers (seen with a VBR marker). Preserve this opaque
            // frame verbatim; do not reinterpret it as v2.2 or stop parsing.
            // Keep the exception specific and require unencoded, zero flags.
            let legacyCM1 = version == 3 && bytes == Data([0x43, 0x4D, 0x31, 0])
                && data[cursor + 8] == 0 && data[cursor + 9] == 0
            guard legacyCM1 || bytes.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
                  let id = String(data: bytes, encoding: .ascii) else { throw MetadataError.malformed }
            // These frames store byte positions that a resized tag invalidates.
            guard !["CHAP", "ASPI", "SEEK"].contains(id) else {
                throw MetadataError.unsupported("ID3 byte-position metadata")
            }
            if version == 2, id == "CRM" {
                throw MetadataError.unsupported("encrypted ID3v2.2 metadata")
            }
            let size = Int(try data.number(cursor + identifierSize, count: sizeBytes, syncSafe: version == 4))
            // Empty placeholders occur in real-world tags (including Windows Media
            // URL frames). The header still advances the cursor; retain unknown frames.
            guard cursor + headerSize + size <= data.count else { throw MetadataError.malformed }
            try visit(id, cursor..<(cursor + headerSize + size))
            cursor += headerSize + size
        }
    }

    /// Stream directly from the source into the final staging file, hashing the
    /// unchanged audio bytes as they are copied. The source is never opened for writing.
    static func write(from source: URL, to destination: URL, edit: MetadataEdit) throws -> Data {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let size = try input.seekToEnd()
        let offset = try audioOffset(input)
        guard offset <= size else { throw MetadataError.malformed }
        let oldHeader = offset > 0 ? try MetadataIO.read(input, at: 0, count: 10) : Data()
        let old = offset > 0 ? try MetadataIO.read(input, at: 10, count: Int(offset - 10)) : Data()
        let tagData = try tag(old, version: oldHeader.isEmpty ? 4 : oldHeader[3], edit: edit)
        let output = try FileHandle(forWritingTo: destination); defer { try? output.close() }
        try output.write(contentsOf: tagData)
        var digest = SHA256()
        try MetadataIO.copyRange(input, output, offset: offset, count: size - offset) { digest.update(data: $0) }
        try output.synchronize()
        return Data(digest.finalize())
    }
    private static func position(_ number: Int, _ total: Int) -> String {
        total > 0 ? "\(number)/\(total)" : number > 0 ? "\(number)" : ""
    }
}

