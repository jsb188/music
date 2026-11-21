import XCTest
@testable import MusicCore

final class PlayerPaletteTests: XCTestCase {
    func testNoArtworkUsesExactDefaultSurfaceColors() {
        let dark = PlayerPalette(primaryColor: nil, isDark: true)
        let light = PlayerPalette(primaryColor: nil, isDark: false)
        XCTAssertEqual(dark.background, AlbumColor(red: 17.0 / 255, green: 17.0 / 255, blue: 17.0 / 255))
        XCTAssertEqual(light.background, AlbumColor(red: 238.0 / 255, green: 238.0 / 255, blue: 238.0 / 255))
        XCTAssertEqual(dark.alternateRow, AlbumColor(red: 25.0 / 255, green: 25.0 / 255, blue: 25.0 / 255))
        XCTAssertEqual(light.alternateRow, AlbumColor(red: 230.0 / 255, green: 230.0 / 255, blue: 230.0 / 255))
        XCTAssertEqual(dark.selection, AlbumColor(red: 41.0 / 255, green: 41.0 / 255, blue: 41.0 / 255))
        XCTAssertEqual(light.selection, AlbumColor(red: 214.0 / 255, green: 214.0 / 255, blue: 214.0 / 255))
        XCTAssertEqual(dark.playingBackground.red, 0.36, accuracy: 0.000001)
        XCTAssertEqual(light.playingBackground.red, 0.80, accuracy: 0.000001)
        XCTAssertEqual(dark.sidebar, AlbumColor(red: 0, green: 0, blue: 0))
        XCTAssertEqual(light.sidebar, AlbumColor(red: 1, green: 1, blue: 1))
        for (darkColor, lightColor) in zip([dark.background, dark.alternateRow, dark.selection, dark.sidebar],
                                          [light.background, light.alternateRow, light.selection, light.sidebar]) {
            XCTAssertEqual(darkColor.red + lightColor.red, 1, accuracy: 0.000001)
            XCTAssertEqual(darkColor.green + lightColor.green, 1, accuracy: 0.000001)
            XCTAssertEqual(darkColor.blue + lightColor.blue, 1, accuracy: 0.000001)
        }
        XCTAssertEqual(dark.row, dark.background)
        XCTAssertEqual(light.row, light.background)
        XCTAssertNotEqual(dark.row, dark.alternateRow)
        XCTAssertNotEqual(light.row, light.alternateRow)
        for palette in [dark, light] {
            for surface in [palette.sidebar, palette.background, palette.row, palette.alternateRow, palette.selection] {
                XCTAssertGreaterThanOrEqual(contrast(palette.foreground, surface), 7)
                XCTAssertGreaterThanOrEqual(contrast(palette.secondaryForeground, surface), 4.5)
                XCTAssertGreaterThanOrEqual(contrast(palette.accent, surface), 4.5)
            }
            XCTAssertGreaterThanOrEqual(contrast(palette.playingForeground, palette.playingBackground), 4.5)
        }
    }

    func testContrastAndRowSeparationAcrossRGBGamut() {
        // Includes black, white, grayscale, saturated primaries/secondaries and
        // intermediate colors. Playing text always follows the appearance.
        for red in stride(from: 0.0, through: 1.0, by: 0.1) {
            for green in stride(from: 0.0, through: 1.0, by: 0.1) {
                for blue in stride(from: 0.0, through: 1.0, by: 0.1) {
                    let primary = AlbumColor(red: red, green: green, blue: blue)
                    for isDark in [false, true] {
                        let palette = PlayerPalette(primaryColor: primary, isDark: isDark)
                        for surface in [palette.background, palette.row, palette.alternateRow, palette.selection] {
                            for channel in [surface.red, surface.green, surface.blue] {
                                XCTAssertGreaterThanOrEqual(channel, 17.0 / 255)
                                XCTAssertLessThanOrEqual(channel, 1)
                            }
                            XCTAssertGreaterThanOrEqual(contrast(palette.foreground, surface), 7)
                            XCTAssertGreaterThanOrEqual(contrast(palette.secondaryForeground, surface), 4.5)
                            XCTAssertGreaterThanOrEqual(contrast(palette.accent, surface), 4.5)
                        }
                        for channel in [palette.playingBackground.red, palette.playingBackground.green, palette.playingBackground.blue] {
                            XCTAssertTrue(channel.isFinite)
                            XCTAssertGreaterThanOrEqual(channel, 0)
                            XCTAssertLessThanOrEqual(channel, 1)
                        }
                        XCTAssertGreaterThanOrEqual(contrast(palette.playingForeground, palette.playingBackground), 4.5)
                        XCTAssertGreaterThanOrEqual(contrast(palette.playingForeground, palette.selection), 4.5)
                        let text = isDark ? 1.0 : 0.0
                        XCTAssertEqual(palette.playingForeground, AlbumColor(red: text, green: text, blue: text))
                        XCTAssertNotEqual(palette.row, palette.alternateRow)
                        if isDark {
                            XCTAssertGreaterThan(luminance(palette.alternateRow), luminance(palette.row))
                        } else {
                            XCTAssertLessThan(luminance(palette.alternateRow), luminance(palette.row))
                        }
                    }
                }
            }
        }
    }

    func testPlayingFillAdjustsForFixedTextWithoutChangingHue() {
        let blue = AlbumColor(red: 0, green: 0.25, blue: 1)
        let yellow = AlbumColor(red: 1, green: 1, blue: 0)
        let light = PlayerPalette(primaryColor: blue, isDark: false)
        let dark = PlayerPalette(primaryColor: yellow, isDark: true)
        // Dark yellow needs correction for white text; light blue already has
        // enough contrast with black and retains its requested lightness.
        XCTAssertEqual(hsl(light.playingBackground).lightness, 0.84 - 0.10, accuracy: 0.000001)
        XCTAssertLessThan(hsl(dark.playingBackground).lightness, 0.185 + 0.26)
        XCTAssertEqual(hsl(light.playingBackground).hue, 225.0 / 360, accuracy: 0.000001)
        XCTAssertEqual(hsl(dark.playingBackground).hue, 60.0 / 360, accuracy: 0.000001)
        for palette in [light, dark] {
            XCTAssertGreaterThanOrEqual(contrast(palette.playingForeground, palette.playingBackground), 4.5)
        }
    }

    func testPlayingBackgroundKeepsHueAndBoostsHSLSaturationAndLightness() {
        let blue = AlbumColor(red: 0, green: 0.25, blue: 1)
        let dark = PlayerPalette(primaryColor: blue, isDark: true)
        let light = PlayerPalette(primaryColor: blue, isDark: false)
        // Selection stays at HSL (225°, 17/37, .185) and (225°, .375, .84).
        // The playing fill moves saturation 72% toward full and lightness
        // up by .26 / down by .10, with extra adjustment for text contrast.
        for (palette, oldSaturation, oldLightness, shift) in [
            (dark, 17.0 / 37, 0.185, 0.26), (light, 0.375, 0.84, -0.10)
        ] {
            let selected = hsl(palette.selection)
            XCTAssertEqual(selected.hue, 225.0 / 360, accuracy: 0.000001)
            XCTAssertEqual(selected.saturation, oldSaturation, accuracy: 0.000001)
            XCTAssertEqual(selected.lightness, oldLightness, accuracy: 0.000001)
            let playing = hsl(palette.playingBackground)
            XCTAssertEqual(playing.hue, 225.0 / 360, accuracy: 0.000001)
            XCTAssertEqual(playing.saturation, oldSaturation + 0.72 * (1 - oldSaturation), accuracy: 0.000001)
            XCTAssertEqual(playing.lightness, oldLightness + shift, accuracy: 0.000001)
            XCTAssertLessThan(playing.saturation, oldSaturation + 0.8 * (1 - oldSaturation))
        }
    }

    func testPlayingBackgroundFromGrayscaleArtworkRemainsNeutral() {
        for value in [0.0, 0.02, 0.2, 0.5, 1.0] {
            let gray = AlbumColor(red: value, green: value, blue: value)
            for isDark in [false, true] {
                let background = PlayerPalette(primaryColor: gray, isDark: isDark).playingBackground
                XCTAssertEqual(background.red, background.green)
                XCTAssertEqual(background.green, background.blue)
                let source = value / max(0.2, value)
                let initial = isDark ? 0.10 + 0.17 * source + 0.26 : 0.78 + 0.12 * source - 0.10
                if isDark { XCTAssertLessThanOrEqual(background.red, initial) }
                else { XCTAssertEqual(background.red, initial, accuracy: 0.000001) }
            }
        }
    }

    func testPlayingForegroundAlwaysFollowsAppearance() {
        let blue = AlbumColor(red: 0, green: 0.25, blue: 1)
        let yellow = AlbumColor(red: 1, green: 1, blue: 0)
        let white = AlbumColor(red: 1, green: 1, blue: 1)
        let black = AlbumColor(red: 0, green: 0, blue: 0)
        for primary in [blue, yellow, white, black] {
            XCTAssertEqual(PlayerPalette(primaryColor: primary, isDark: true).playingForeground, white)
            XCTAssertEqual(PlayerPalette(primaryColor: primary, isDark: false).playingForeground, black)
        }
    }

    func testArtworkKeepsItsHueAndTextFollowsAppearance() {
        let red = AlbumColor(red: 1, green: 0.05, blue: 0)
        let blue = AlbumColor(red: 0, green: 0.05, blue: 1)
        for isDark in [false, true] {
            let redPalette = PlayerPalette(primaryColor: red, isDark: isDark)
            let bluePalette = PlayerPalette(primaryColor: blue, isDark: isDark)
            XCTAssertGreaterThan(redPalette.background.red, redPalette.background.green)
            XCTAssertGreaterThan(redPalette.background.green, redPalette.background.blue)
            XCTAssertGreaterThan(bluePalette.background.blue, bluePalette.background.green)
            XCTAssertEqual(redPalette.foreground, bluePalette.foreground)
            XCTAssertEqual(redPalette.secondaryForeground, bluePalette.secondaryForeground)
            XCTAssertEqual(redPalette.foreground.red > 0.5, isDark)
        }
    }

    func testDimSaturatedArtworkRetainsVisibleTint() {
        let dim = AlbumColor(red: 0.02, green: 0.01, blue: 0.20)
        let bright = AlbumColor(red: 0.1, green: 0.05, blue: 1)
        for isDark in [false, true] {
            let dimPalette = PlayerPalette(primaryColor: dim, isDark: isDark)
            let brightPalette = PlayerPalette(primaryColor: bright, isDark: isDark)
            for (dimSurface, brightSurface) in zip(
                [dimPalette.background, dimPalette.alternateRow],
                [brightPalette.background, brightPalette.alternateRow]
            ) {
                XCTAssertEqual(dimSurface.red, brightSurface.red, accuracy: 0.000001)
                XCTAssertEqual(dimSurface.green, brightSurface.green, accuracy: 0.000001)
                XCTAssertEqual(dimSurface.blue, brightSurface.blue, accuracy: 0.000001)
                XCTAssertGreaterThan(dimSurface.blue - dimSurface.red, 0.05)
            }
        }
    }

    private func contrast(_ first: AlbumColor, _ second: AlbumColor) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func luminance(_ color: AlbumColor) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private func hsl(_ color: AlbumColor) -> (hue: Double, saturation: Double, lightness: Double) {
        let maximum = max(color.red, color.green, color.blue)
        let minimum = min(color.red, color.green, color.blue)
        let lightness = (maximum + minimum) / 2, chroma = maximum - minimum
        guard chroma > 0 else { return (0, 0, lightness) }
        let sector: Double
        if maximum == color.red { sector = (color.green - color.blue) / chroma }
        else if maximum == color.green { sector = (color.blue - color.red) / chroma + 2 }
        else { sector = (color.red - color.green) / chroma + 4 }
        return ((sector < 0 ? sector + 6 : sector) / 6,
                chroma / (1 - abs(2 * lightness - 1)), lightness)
    }
}
