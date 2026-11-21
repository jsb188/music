import Foundation

/// Opaque sRGB colors derived from the cover. Normal and selected rows retain the
/// appearance's text colors; the playing fill adapts to fixed white or black text.
public struct PlayerPalette: Equatable, Sendable {
    public let sidebar: AlbumColor
    public let background: AlbumColor
    public let row: AlbumColor
    public let alternateRow: AlbumColor
    public let selection: AlbumColor
    public let foreground: AlbumColor
    public let titleForeground: AlbumColor
    public let secondaryForeground: AlbumColor
    public let playingBackground: AlbumColor
    public let playingForeground: AlbumColor
    public let accent: AlbumColor

    public init(primaryColor: AlbumColor?, isDark: Bool) {
        sidebar = Self.gray(isDark ? 0 : 1)
        titleForeground = Self.gray(isDark ? 250.0 / 255 : 21.0 / 255)
        let source: AlbumColor
        if let primaryColor {
            // Lift dim cover colors before deriving surface shades, preserving
            // their RGB proportions. Near-black artwork remains subdued.
            let brightness = max(0.2, primaryColor.red, primaryColor.green, primaryColor.blue)
            source = AlbumColor(red: primaryColor.red / brightness,
                                green: primaryColor.green / brightness,
                                blue: primaryColor.blue / brightness)
        } else {
            source = Self.gray(isDark ? 0 : 1)
        }
        // Keep the vivid base independent of the neutral selection override.
        let muted = Self.shade(source, base: isDark ? 0.10 : 0.78, amount: isDark ? 0.17 : 0.12)
        if isDark {
            // Keep artwork-derived surfaces above a #111111 minimum.
            let minimumSurface = 17.0 / 255
            background = primaryColor == nil ? Self.gray(17.0 / 255) : Self.shade(source, base: minimumSurface, amount: 0.12)
            row = background
            alternateRow = primaryColor == nil ? Self.gray(25.0 / 255) : Self.shade(background, base: 0.02, amount: 1)
            selection = primaryColor == nil ? Self.gray(41.0 / 255) : muted
            foreground = Self.gray(0.96)
            secondaryForeground = Self.gray(0.78)
            accent = Self.shade(source, base: 0.74, amount: 0.20)
        } else {
            background = primaryColor == nil ? Self.gray(238.0 / 255) : Self.shade(source, base: 0.94, amount: 0.06)
            row = background
            alternateRow = primaryColor == nil ? Self.gray(230.0 / 255) : Self.shade(background, base: -0.02, amount: 1)
            selection = primaryColor == nil ? Self.gray(214.0 / 255) : muted
            foreground = Self.gray(0.10)
            secondaryForeground = Self.gray(0.32)
            accent = Self.shade(source, base: 0.06, amount: 0.22)
        }
        playingBackground = Self.vividFill(muted, isDark: isDark)
        playingForeground = Self.gray(isDark ? 1 : 0)
    }

    /// Move HSL saturation 72% toward full and shift lightness +26 percentage
    /// points in dark mode or -10 in light mode. Scaling channels preserves hue without
    /// a round trip through hue sectors. Limit lightness for readable fixed text;
    /// grayscale stays neutral, independently of the selection override.
    private static func vividFill(_ color: AlbumColor, isDark: Bool) -> AlbumColor {
        let maximum = max(color.red, color.green, color.blue)
        let minimum = min(color.red, color.green, color.blue)
        let lightness = (maximum + minimum) / 2
        let adjustedLightness = min(1, max(0, lightness + (isDark ? 0.26 : -0.10)))
        let chroma = maximum - minimum
        let saturation = chroma > 0 ? chroma / (1 - abs(2 * lightness - 1)) : 0
        let adjustedSaturation = saturation + 0.72 * (1 - saturation)
        func fill(at lightnessValue: Double) -> AlbumColor {
            guard chroma > 0 else { return gray(lightnessValue) }
            let scale = (1 - abs(2 * lightnessValue - 1)) * adjustedSaturation / chroma
            return AlbumColor(red: lightnessValue + (color.red - lightness) * scale,
                              green: lightnessValue + (color.green - lightness) * scale,
                              blue: lightnessValue + (color.blue - lightness) * scale)
        }
        func readable(_ candidate: AlbumColor) -> Bool {
            contrast(luminance(candidate), isDark ? 1 : 0) >= 4.5
        }
        let candidate = fill(at: adjustedLightness)
        if readable(candidate) { return candidate }
        let target = isDark ? 0.0 : 1.0
        func adjustedFill(_ amount: Double) -> AlbumColor {
            fill(at: adjustedLightness + (target - adjustedLightness) * amount)
        }
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if readable(adjustedFill(middle)) { high = middle } else { low = middle }
        }
        return adjustedFill(high)
    }

    private static func luminance(_ color: AlbumColor) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private static func contrast(_ firstLuminance: Double, _ secondLuminance: Double) -> Double {
        (max(firstLuminance, secondLuminance) + 0.05) / (min(firstLuminance, secondLuminance) + 0.05)
    }

    private static func gray(_ value: Double) -> AlbumColor {
        AlbumColor(red: value, green: value, blue: value)
    }

    /// This computes the final RGB values once. The resulting color is opaque.
    private static func shade(_ color: AlbumColor, base: Double, amount: Double) -> AlbumColor {
        func channel(_ value: Double) -> Double {
            base + amount * (value.isFinite ? min(1, max(0, value)) : 0)
        }
        return AlbumColor(red: channel(color.red), green: channel(color.green), blue: channel(color.blue))
    }
}
