import AppKit
import SwiftUI
import MusicCore

enum MusicLayout {
    static let contentInset: CGFloat = 16
    static let tableColumnSpacing: CGFloat = 12
    static let coverSize: CGFloat = 40
    static let coverCornerRadius: CGFloat = 8
    static let playerButtonPadding: CGFloat = 4
    static let miniPlayerMinimumWidth: CGFloat = 360
    static let miniPlayerDefaultWidth: CGFloat = 390
    static let miniPlayerFooterHeight: CGFloat = 122
    static let miniPlayerListMinimumHeight: CGFloat = 140
}

enum PlayerAppearance: String, CaseIterable {
    case system, light, dark

    var title: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension ShuffleMode {
    var buttonTitle: String {
        switch self {
        case .off: "No shuffle"
        case .tracks: "Shuffle songs"
        case .albums: "Shuffle albums"
        }
    }
}

extension AlbumColor {
    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
}

private struct PlayerPaletteKey: EnvironmentKey {
    static let defaultValue = PlayerPalette(primaryColor: nil, isDark: false)
}

extension EnvironmentValues {
    var playerPalette: PlayerPalette {
        get { self[PlayerPaletteKey.self] }
        set { self[PlayerPaletteKey.self] = newValue }
    }
}
