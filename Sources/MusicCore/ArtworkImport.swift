import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ArtworkImport {
    /// Preserve supported cover formats; embed WebP as a compatible JPEG.
    public static func prepare(_ data: Data) throws -> Data {
        guard data.count <= 20 * 1024 * 1024 else { throw ImportError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { throw ImportError.invalidImage }
        if type == UTType.jpeg.identifier as CFString || type == UTType.png.identifier as CFString { return data }
        guard type == UTType.webP.identifier as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              ArtworkDecoder.safeDimensions(width: width.doubleValue, height: height.doubleValue),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width.intValue, height.intValue),
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ImportError.invalidImage
        }
        // JPEG has no alpha channel. Flatten transparent covers against white.
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        let encoded = NSMutableData()
        guard let opaque = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImportError.invalidImage
        }
        CGImageDestinationAddImage(destination, opaque, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImportError.invalidImage }
        guard encoded.length <= 20 * 1024 * 1024 else { throw ImportError.tooLarge }
        return encoded as Data
    }

    private enum ImportError: LocalizedError {
        case invalidImage, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidImage: "Could not read this cover image. Choose a valid JPEG, PNG, or WebP image up to 8192 pixels per side and 16 megapixels."
            case .tooLarge: "Choose artwork smaller than 20 MB, including after JPEG conversion."
            }
        }
    }
}
