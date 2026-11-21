import Foundation
import CoreGraphics

/// An opaque sRGB color. Appearance-specific shades are derived by the UI.
public struct AlbumColor: Codable, Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = Self.component(red)
        self.green = Self.component(green)
        self.blue = Self.component(blue)
    }

    private static func component(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    var isValid: Bool {
        [red, green, blue].allSatisfy { $0.isFinite && (0...1).contains($0) }
    }

    /// Prefer a prominent, vivid color over neutral backgrounds. Quantized RGB
    /// groups keep unrelated hues separate; transparent pixels do not vote.
    static func dominant(in image: CGImage) -> AlbumColor? {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                    bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard rendered else { return nil }
        struct Bucket {
            var count = 0
            var red = 0.0
            var green = 0.0
            var blue = 0.0

            var color: AlbumColor {
                let divisor = Double(count) * 255
                return AlbumColor(red: red / divisor, green: green / divisor, blue: blue / divisor)
            }

            var vibrancy: Double {
                let value = color
                let brightest = max(value.red, value.green, value.blue)
                let chroma = brightest - min(value.red, value.green, value.blue)
                // Exclude washed-out neutrals and nearly black colors, even when
                // a dark pixel has high relative saturation.
                guard brightest > 0, chroma >= 0.12, chroma / brightest >= 0.25 else { return 0 }
                return chroma * sqrt(Double(count))
            }
        }
        var buckets = [Bucket](repeating: Bucket(), count: 4096)
        var visibleCount = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[offset + 3])
            guard alpha >= 128 else { continue }
            visibleCount += 1
            // Undo premultiplication so partially transparent artwork keeps its hue.
            let r = min(255, Double(pixels[offset]) * 255 / alpha)
            let g = min(255, Double(pixels[offset + 1]) * 255 / alpha)
            let b = min(255, Double(pixels[offset + 2]) * 255 / alpha)
            let index = (Int(r) >> 4) << 8 | (Int(g) >> 4) << 4 | (Int(b) >> 4)
            buckets[index].count += 1
            buckets[index].red += r
            buckets[index].green += g
            buckets[index].blue += b
        }
        guard let mostCommon = buckets.max(by: { $0.count < $1.count }), mostCommon.count > 0 else { return nil }
        // A tiny colorful speck should not define the whole theme. Use visible
        // pixels so transparent margins do not suppress the artwork's colors.
        let minimumCount = max(4, Int(ceil(Double(visibleCount) * 0.01)))
        var vivid: Bucket?
        var bestVibrancy = 0.0
        for bucket in buckets where bucket.count >= minimumCount {
            let vibrancy = bucket.vibrancy
            if vibrancy > bestVibrancy {
                vivid = bucket
                bestVibrancy = vibrancy
            }
        }
        return (vivid ?? mostCommon).color
    }
}
