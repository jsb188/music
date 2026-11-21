import Foundation
import CryptoKit

struct MP4Atom {
    var type: Data
    var payload: Data
    var encoded: Data { .number(UInt64(payload.count + 8)) + type + payload }
    init(_ name: String, _ payload: Data) { self.type = Data(name.utf8); self.payload = payload }
    init(type: Data, payload: Data) { self.type = type; self.payload = payload }
    func isType(_ name: String) -> Bool { type == Data(name.utf8) }
}

enum MP4Editor {
    static func atoms(_ data: Data) throws -> [MP4Atom] {
        var result: [MP4Atom] = []; var offset = 0
        while offset < data.count {
            guard offset + 8 <= data.count else { throw MetadataError.malformed }
            var size = try data.number(offset); var header = 8
            if size == 1 { size = try data.number(offset + 8, count: 8); header = 16 }
            if size == 0 { size = UInt64(data.count - offset) }
            guard size >= header, size <= data.count - offset else { throw MetadataError.malformed }
            result.append(MP4Atom(type: data.slice((offset + 4)..<(offset + 8)), payload: data.slice((offset + header)..<(offset + Int(size)))))
            offset += Int(size)
        }
        return result
    }

    static func editedMovie(_ movie: Data, edit: MetadataEdit) throws -> Data {
        var children = try atoms(movie)
        guard !children.contains(where: { $0.isType("mvex") }) else { throw MetadataError.unsupported("fragmented M4A") }
        let udtaIndices = children.indices.filter { children[$0].isType("udta") }
        guard udtaIndices.count <= 1 else { throw MetadataError.unsupported("multiple user-data containers") }
        let udtaIndex = udtaIndices.first
        var user = try udtaIndex.map { try atoms(children[$0].payload) } ?? []
        let metaIndices = user.indices.filter { user[$0].isType("meta") }
        guard metaIndices.count <= 1 else { throw MetadataError.unsupported("multiple metadata containers") }
        let metaIndex = metaIndices.first
        var metadata: [MP4Atom]
        if let index = metaIndex {
            guard user[index].payload.count >= 4, user[index].payload.prefix(4) == Data([0, 0, 0, 0]) else { throw MetadataError.malformed }
            metadata = try atoms(user[index].payload.slice(4..<user[index].payload.count))
            guard !metadata.contains(where: { $0.isType("keys") }) else { throw MetadataError.unsupported("key-indexed MP4 metadata") }
            if let handler = metadata.first(where: { $0.isType("hdlr") }) {
                guard handler.payload.count >= 12, handler.payload.slice(8..<12) == Data("mdir".utf8) else { throw MetadataError.unsupported("non-iTunes metadata handler") }
            }
        } else {
            metadata = [MP4Atom("hdlr", Data(repeating: 0, count: 8) + Data("mdirappl".utf8) + Data(repeating: 0, count: 9))]
        }
        let listIndices = metadata.indices.filter { metadata[$0].isType("ilst") }
        guard listIndices.count <= 1 else { throw MetadataError.unsupported("multiple metadata item lists") }
        let listIndex = listIndices.first
        var items = try listIndex.map { try atoms(metadata[$0].payload) } ?? []
        let fields: [(Data, String)] = [(Data([0xa9, 0x6e, 0x61, 0x6d]), edit.title), (Data([0xa9, 0x41, 0x52, 0x54]), edit.artist), (Data([0xa9, 0x61, 0x6c, 0x62]), edit.album), (Data("aART".utf8), edit.albumArtist)]
        let replaced = fields.map(\.0) + [Data("trkn".utf8), Data("disk".utf8)] + (edit.artwork == nil ? [] : [Data("covr".utf8)])
        items.removeAll { replaced.contains($0.type) }
        func item(_ key: Data, _ value: Data, kind: UInt64) -> MP4Atom {
            MP4Atom(type: key, payload: MP4Atom("data", .number(kind) + Data(repeating: 0, count: 4) + value).encoded)
        }
        for (key, value) in fields where !value.isEmpty { items.append(item(key, Data(value.utf8), kind: 1)) }
        for (key, number, total) in [("trkn", edit.trackNumber, edit.trackTotal), ("disk", edit.discNumber, edit.discTotal)] where number > 0 || total > 0 {
            var value = Data([0, 0])
            value.append(Data.number(UInt64(number), count: 2))
            value.append(Data.number(UInt64(total), count: 2))
            if key == "trkn" { value.append(contentsOf: [0, 0]) }
            items.append(item(Data(key.utf8), value, kind: 0))
        }
        if let art = edit.artwork, !art.isEmpty { items.append(item(Data("covr".utf8), art, kind: art.starts(with: [0x89, 0x50, 0x4e, 0x47]) ? 14 : 13)) }
        let list = MP4Atom("ilst", items.reduce(into: Data()) { $0.append($1.encoded) })
        if let index = listIndex { metadata[index] = list } else { metadata.append(list) }
        let meta = MP4Atom("meta", Data(repeating: 0, count: 4) + metadata.reduce(into: Data()) { $0.append($1.encoded) })
        if let index = metaIndex { user[index] = meta } else { user.append(meta) }
        let udta = MP4Atom("udta", user.reduce(into: Data()) { $0.append($1.encoded) })
        if let index = udtaIndex { children[index] = udta } else { children.append(udta) }
        let result = MP4Atom("moov", children.reduce(into: Data()) { $0.append($1.encoded) }).encoded
        guard result.count <= MetadataIO.limit else { throw MetadataError.unsupported("metadata exceeds 64 MB") }
        return result
    }

    struct Location { var type: String; var offset: UInt64; var size: UInt64; var header: Int }
    static func locations(_ handle: FileHandle) throws -> [Location] {
        let length = try handle.seekToEnd(); var offset: UInt64 = 0; var locations: [Location] = []
        while offset < length {
            let data = try MetadataIO.read(handle, at: offset, count: 8)
            var size = try data.number(0); var header = 8
            if size == 1 { size = try MetadataIO.read(handle, at: offset + 8, count: 8).number(0, count: 8); header = 16 }
            guard size != 0 else { throw MetadataError.unsupported("open-ended MP4 atoms") }
            guard size >= header, size <= length - offset else { throw MetadataError.malformed }
            let type = String(data: data.slice(4..<8), encoding: .ascii) ?? ""
            locations.append(Location(type: type, offset: offset, size: size, header: header)); offset += size
        }
        return locations
    }

    /// Preserve all media offsets. A front movie atom becomes a same-sized free
    /// atom; the new movie is appended. A trailing movie is replaced without growth.
    static func write(from source: URL, to destination: URL, edit: MetadataEdit) throws -> Data {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let top = try locations(input)
        guard top.filter({ $0.type == "moov" }).count == 1,
              top.contains(where: { $0.type == "mdat" }), top.contains(where: { $0.type == "ftyp" }),
              !top.contains(where: { ["moof", "sidx", "mfra"].contains($0.type) }),
              let movie = top.first(where: { $0.type == "moov" }), movie.size <= MetadataIO.limit else {
            throw MetadataError.unsupported("unsupported M4A atom layout")
        }
        let payload = try MetadataIO.read(input, at: movie.offset + UInt64(movie.header), count: Int(movie.size) - movie.header)
        let edited = try editedMovie(payload, edit: edit)
        let trailingMovie = movie.offset + movie.size == (try input.seekToEnd())
        let output = try FileHandle(forWritingTo: destination); defer { try? output.close() }
        var digest = SHA256()
        for atom in top {
            try Task.checkCancellation()
            if atom.type == "moov" {
                if trailingMovie { try output.write(contentsOf: edited) }
                else {
                    var header = try MetadataIO.read(input, at: atom.offset, count: atom.header)
                    header.replaceSubrange(4..<8, with: Data("free".utf8))
                    try output.write(contentsOf: header)
                    try MetadataIO.copyRange(input, output, offset: atom.offset + UInt64(atom.header), count: atom.size - UInt64(atom.header))
                }
            } else if atom.type == "mdat" {
                try output.write(contentsOf: MetadataIO.read(input, at: atom.offset, count: atom.header))
                try MetadataIO.copyRange(input, output, offset: atom.offset + UInt64(atom.header), count: atom.size - UInt64(atom.header)) { digest.update(data: $0) }
            } else {
                try MetadataIO.copyRange(input, output, offset: atom.offset, count: atom.size)
            }
        }
        if !trailingMovie { try output.write(contentsOf: edited) }
        try output.synchronize()
        return Data(digest.finalize())
    }

}

