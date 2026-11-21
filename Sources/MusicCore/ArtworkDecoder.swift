import Foundation
import AVFoundation
import ImageIO

/// CGImage is immutable; the wrapper crosses actors without sharing AppKit state.
final class ArtworkImage: NSObject, @unchecked Sendable {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

struct DecodedArtwork: Sendable {
    var image: ArtworkImage? = nil
    var writtenBytes = 0
    var missingArtwork = false
}

/// Invoked only by bounded scheduler jobs, outside the main actor.
enum ArtworkDecoder {
    static func load(url: URL, cacheURL: URL?, pixels: Int) async -> DecodedArtwork {
        if let cacheURL, let source = CGImageSourceCreateWithURL(cacheURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let cg = thumbnail(source, pixels: pixels) { return DecodedArtwork(image: ArtworkImage(cg), writtenBytes: 0, missingArtwork: false) }
        guard !Task.isCancelled else { return DecodedArtwork() }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return DecodedArtwork() }
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return DecodedArtwork() }
        guard !Task.isCancelled else { return DecodedArtwork() }
        guard let item = metadata.first(where: { $0.commonKey == .commonKeyArtwork }) else { return DecodedArtwork(missingArtwork: true) }
        guard let bytes = try? await item.load(.dataValue) else { return DecodedArtwork() }
        guard !Task.isCancelled else { return DecodedArtwork() }
        guard bytes.count <= 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = thumbnail(source, pixels: pixels) else { return DecodedArtwork(missingArtwork: true) }
        var writtenBytes = 0
        let encoded = NSMutableData()
        if !Task.isCancelled, let cacheURL, let destination = CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                do { try (encoded as Data).write(to: cacheURL, options: .atomic); writtenBytes = encoded.length }
                catch { /* A thumbnail remains usable if the cache cannot be written. */ }
            }
        }
        return DecodedArtwork(image: ArtworkImage(cg), writtenBytes: writtenBytes)
    }

    private static func thumbnail(_ source: CGImageSource, pixels: Int) -> CGImage? {
        // ImageIO thumbnails subsample JPEGs. Other formats may still need significant
        // decoder working memory: refuse pathological dimensions before asking to decode.
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              safeDimensions(width: width.doubleValue, height: height.doubleValue) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }


    static func safeDimensions(width: Double, height: Double) -> Bool {
        width.isFinite && height.isFinite && width >= 1 && height >= 1 &&
        width <= 8192 && height <= 8192 && width * height <= 16_777_216
    }

}
