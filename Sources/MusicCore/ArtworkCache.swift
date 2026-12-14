import AppKit

/// Main-actor facade: only AppKit image construction lives here. Filesystem access,
/// decoding, request coordination and cache maintenance run off the UI actor.
@MainActor
public final class ArtworkCache {
    public static let shared = ArtworkCache()
    private let repository: ArtworkRepository
    private(set) var generation: UInt64 = 0

    public init(memoryLimit: Int = 16 * 1024 * 1024, cacheDirectory: URL? = nil, diskLimit: Int = 128 * 1024 * 1024) {
        let directory = cacheDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("Cadence/Artwork", isDirectory: true)
        repository = ArtworkRepository(memoryLimit: memoryLimit, directory: directory, diskLimit: diskLimit)
    }

    public func image(for url: URL, pixelSize: Int = 96, priority: ArtworkPriority = .visible) async -> NSImage? {
        let requestedGeneration = generation
        guard let image = await repository.image(for: url, pixels: min(1024, max(32, pixelSize)), generation: requestedGeneration, priority: priority),
              !Task.isCancelled, requestedGeneration == generation else { return nil }
        return NSImage(cgImage: image.cgImage, size: NSSize(width: image.cgImage.width, height: image.cgImage.height))
    }

    public func primaryColor(for url: URL) async -> AlbumColor? {
        let requestedGeneration = generation
        let color = await repository.primaryColor(for: url, generation: requestedGeneration)
        return !Task.isCancelled && requestedGeneration == generation ? color : nil
    }

    /// Synchronous invalidation token prevents in-flight results reaching the UI.
    /// The repository clears its memory before accepting the next generation.
    public func clearMemory() { generation &+= 1 }

    public func trimDiskCache(maxBytes: Int? = nil) async { await repository.trimDiskCache(maxBytes: maxBytes) }

    nonisolated static func safeDimensions(width: Double, height: Double) -> Bool {
        ArtworkDecoder.safeDimensions(width: width, height: height)
    }
}
