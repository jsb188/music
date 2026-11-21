import Foundation

/// Cache state belongs to this actor; the schedulers own each shared request's
/// lifetime and cancel work only after its final consumer leaves.
actor ArtworkRepository {
    typealias Decoder = @Sendable (URL, URL?, Int) async -> DecodedArtwork
    private let memory = NSCache<NSString, ArtworkImage>()
    private let colors = NSCache<NSString, CachedAlbumColor>()
    private var missing = Set<String>()
    private let disk: ArtworkDiskCache
    private let images = ArtworkScheduler<DecodedArtwork>()
    private let palettes = ArtworkScheduler<AlbumColorRecord>(concurrency: 2, capacity: 8)
    private let decode: Decoder
    private var generation: UInt64 = 0

    init(memoryLimit: Int, directory: URL?, diskLimit: Int, decoder: @escaping Decoder = { url, cacheURL, pixels in
        await ArtworkDecoder.load(url: url, cacheURL: cacheURL, pixels: pixels)
    }) {
        memory.totalCostLimit = max(0, memoryLimit); memory.countLimit = 400
        colors.countLimit = 2000
        disk = ArtworkDiskCache(directory: directory, limit: diskLimit)
        decode = decoder
    }

    private func accept(generation requested: UInt64) -> Bool {
        guard requested >= generation, !Task.isCancelled else { return false }
        if requested != generation {
            generation = requested
            memory.removeAllObjects(); colors.removeAllObjects(); missing.removeAll()
        }
        return true
    }

    func image(for url: URL, pixels: Int, generation requested: UInt64,
               priority: ArtworkPriority = .visible) async -> ArtworkImage? {
        guard accept(generation: requested), let version = await disk.version(of: url),
              requested == generation, !Task.isCancelled else { return nil }
        let key = "\(version)|\(pixels)"
        if let cached = memory.object(forKey: key as NSString) { return cached }
        if missing.contains(version) { return nil }
        let cacheURL = await disk.url(for: key, extension: "jpg")
        let decode = self.decode
        let decoded = await images.value(for: "\(requested)|\(key)", priority: priority) {
            let decoded = await decode(url, cacheURL, pixels)
            return await self.store(decoded, url: url, version: version, key: key, pixels: pixels, generation: requested)
        }
        guard requested == generation, !Task.isCancelled else { return nil }
        return decoded?.image
    }

    private func store(_ decoded: DecodedArtwork, url: URL, version: String, key: String,
                       pixels: Int, generation requested: UInt64) async -> DecodedArtwork? {
        // Account for writes even when a decode becomes stale while it is running.
        await disk.didWrite(bytes: decoded.writtenBytes)
        guard await disk.version(of: url) == version, requested == generation, !Task.isCancelled else { return nil }
        if decoded.missingArtwork {
            if missing.count >= 2000 { missing.removeAll(keepingCapacity: true) }
            missing.insert(version)
        }
        if let image = decoded.image { memory.setObject(image, forKey: key as NSString, cost: pixels * pixels * 4) }
        return decoded
    }

    func primaryColor(for url: URL, generation requested: UInt64) async -> AlbumColor? {
        guard accept(generation: requested), let version = await disk.version(of: url),
              requested == generation, !Task.isCancelled else { return nil }
        let key = "palette-v2|\(version)"
        if let cached = colors.object(forKey: key as NSString) { return cached.record.color }
        let record = await palettes.value(for: "\(requested)|\(key)", priority: .playing) {
            await self.extractColor(for: url, version: version, key: key, generation: requested)
        }
        return requested == generation && !Task.isCancelled ? record?.color : nil
    }

    private func extractColor(for url: URL, version: String, key: String, generation requested: UInt64) async -> AlbumColorRecord? {
        if let persisted = await disk.palette(for: key) {
            guard await disk.version(of: url) == version, requested == generation, !Task.isCancelled else { return nil }
            colors.setObject(CachedAlbumColor(persisted), forKey: key as NSString)
            return persisted
        }
        let image = await image(for: url, pixels: 108, generation: requested, priority: .playing)
        guard requested == generation, !Task.isCancelled,
              image != nil || missing.contains(version) else { return nil }
        // Color extraction is bounded by the palette scheduler as well as thumbnail
        // decoding's shared concurrency limit. No AppKit image crosses actors.
        let record = AlbumColorRecord(color: image.flatMap { AlbumColor.dominant(in: $0.cgImage) })
        guard await disk.version(of: url) == version, requested == generation, !Task.isCancelled else { return nil }
        colors.setObject(CachedAlbumColor(record), forKey: key as NSString)
        await disk.write(record, key: key)
        return record
    }

    func trimDiskCache(maxBytes: Int?) async { await disk.trim(maxBytes: maxBytes) }
}

private final class CachedAlbumColor: NSObject {
    let record: AlbumColorRecord
    init(_ record: AlbumColorRecord) { self.record = record }
}
