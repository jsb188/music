import Foundation
import CryptoKit

extension Data {
    func number(_ offset: Int, count: Int = 4, syncSafe: Bool = false) throws -> UInt64 {
        guard offset >= 0, offset + count <= self.count else { throw MetadataError.malformed }
        var value: UInt64 = 0
        for byte in self[offset..<(offset + count)] {
            if syncSafe && byte > 127 { throw MetadataError.malformed }
            value = (value << (syncSafe ? 7 : 8)) | UInt64(byte)
        }
        return value
    }
    static func number(_ value: UInt64, count: Int = 4, syncSafe: Bool = false) -> Data {
        Data((0..<count).reversed().map { UInt8((value >> ($0 * (syncSafe ? 7 : 8))) & (syncSafe ? 127 : 255)) })
    }
    func slice(_ range: Range<Int>) -> Data { Data(self[range]) }
}

enum MetadataIO {
    static let limit = 64 * 1024 * 1024
    static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else { throw MetadataError.malformed }
        return data
    }

    static func copyRange(_ input: FileHandle, _ output: FileHandle, offset: UInt64, count: UInt64, hash: ((Data) -> Void)? = nil) throws {
        try input.seek(toOffset: offset)
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try input.read(upToCount: Int(min(1_048_576, remaining))) ?? Data()
            guard !data.isEmpty else { throw MetadataError.malformed }
            try output.write(contentsOf: data)
            hash?(data)
            remaining -= UInt64(data.count)
        }
    }

    static func audioDigest(_ url: URL, mp3: Bool) throws -> Data {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let length = try file.seekToEnd()
        let ranges: [(UInt64, UInt64)]
        if mp3 { let offset = try ID3Editor.audioOffset(file); guard offset <= length else { throw MetadataError.malformed }; ranges = [(offset, length - offset)] }
        else { ranges = try MP4Editor.locations(file).filter { $0.type == "mdat" }.map { ($0.offset + UInt64($0.header), $0.size - UInt64($0.header)) } }
        var digest = SHA256()
        for (offset, length) in ranges {
            try file.seek(toOffset: offset); var remaining = length
            while remaining > 0 {
                try Task.checkCancellation()
                let data = try file.read(upToCount: Int(min(1_048_576, remaining))) ?? Data()
                guard !data.isEmpty else { throw MetadataError.malformed }
                digest.update(data: data); remaining -= UInt64(data.count)
            }
        }
        return Data(digest.finalize())
    }
}
