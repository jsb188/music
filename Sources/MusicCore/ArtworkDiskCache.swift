import Foundation
import CryptoKit

struct AlbumColorRecord: Codable, Sendable {
    let color: AlbumColor?
}

/// Owns synchronous filesystem work so neither stat calls nor cache maintenance
/// block AppKit. Thumbnail decoding has its own bounded request scheduler.
actor ArtworkDiskCache {
    private let directory: URL?
    private let limit: Int
    private var prepared = false
    private var bytesSinceTrim = 0
    private var writesSinceTrim = 0

    init(directory: URL?, limit: Int) { self.directory = directory; self.limit = max(0, limit) }

    func version(of url: URL) -> String? {
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        return "\(url.path)|\(modified.timeIntervalSince1970)|\(size)"
    }

    func url(for key: String, extension suffix: String) -> URL? {
        if !prepared {
            if let directory { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            prepared = true
        }
        return directory?.appendingPathComponent(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + "." + suffix)
    }

    func palette(for key: String) -> AlbumColorRecord? {
        guard let url = url(for: key, extension: "palette"),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024,
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(AlbumColorRecord.self, from: data),
              record.color?.isValid != false else { return nil }
        return record
    }

    func write(_ record: AlbumColorRecord, key: String) {
        guard !Task.isCancelled, let url = url(for: key, extension: "palette"),
              let data = try? JSONEncoder().encode(record) else { return }
        do { try data.write(to: url, options: .atomic); didWrite(bytes: data.count) }
        catch { /* The in-memory palette remains usable when disk storage fails. */ }
    }

    func didWrite(bytes: Int) {
        guard bytes > 0 else { return }
        bytesSinceTrim += bytes
        writesSinceTrim += 1
        if bytesSinceTrim >= max(1, min(8 * 1024 * 1024, limit / 8)) || writesSinceTrim >= 128 { trim() }
    }

    func trim(maxBytes: Int? = nil) {
        guard let directory else { return }
        bytesSinceTrim = 0; writesSinceTrim = 0
        let budget = max(0, maxBytes ?? limit)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        let entries = urls.filter { $0.pathExtension == "jpg" || $0.pathExtension == "palette" }.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { return nil }
            return (url, size, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        for entry in entries where total > budget {
            do { try fm.removeItem(at: entry.0); total -= entry.1 } catch { }
        }
    }
}
