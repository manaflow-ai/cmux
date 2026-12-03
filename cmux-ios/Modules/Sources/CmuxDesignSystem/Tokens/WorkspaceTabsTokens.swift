import SwiftUI
import UIKit

// Colors of a workspace's tabs screen (the Safari-style tab grid and its tab groups).

extension Palette {
    /// The tab grid's wallpaper: the top and the bottom of its gradient.
    public static let tabGridTop = ColorToken(dark: RGBA(0x1C1C1E), light: RGBA(0xF2F2F7))
    public static let tabGridBottom = ColorToken(dark: RGBA(0x000000), light: RGBA(0xE5E5EA))

    /// The tab grid's Done disc and a page's load line. Done keeps a white checkmark, so this is a
    /// near-black in light and a mid gray in dark (the app's own accent would hide the glyph).
    public static let tabsAccent = ColorToken(dark: RGBA(0x636366), light: RGBA(0x1C1C1E))

    /// Text and glyphs on a tab group's color.
    public static let onTabGroup = ColorToken(RGBA(0xFFFFFF))

    /// A tab group's color: one of the Mac's nine group colors by name (the system's own colors, so
    /// they follow the appearance), or a custom `#RRGGBB`. An unknown name is gray.
    public static func tabGroup(_ token: String) -> Color {
        switch token {
        case "blue": return .blue
        case "red": return .red
        case "yellow": return .yellow
        case "green": return .green
        case "pink": return .pink
        case "purple": return .purple
        case "cyan": return .cyan
        case "orange": return .orange
        default:
            if let custom = RGBA(hex: token), token.hasPrefix("#") {
                return Color(red: custom.red, green: custom.green, blue: custom.blue)
            }
            return .gray
        }
    }

    /// A group color as a menu's swatch draws it: the Mac's muted palette (a hue and a relative
    /// chroma per name), the same in both appearances because a menu's image is drawn once.
    public static func tabGroupSwatch(_ token: String) -> UIColor {
        let hueAndChroma: (hue: Double, chroma: Double) = switch token {
        case "blue": (214, 1)
        case "red": (4, 1)
        case "yellow": (46, 1)
        case "green": (136, 0.9)
        case "pink": (330, 0.95)
        case "purple": (272, 0.9)
        case "cyan": (186, 0.9)
        case "orange": (24, 1)
        default: (0, 0)
        }
        return UIColor(hue: hueAndChroma.hue / 360, saturation: 0.42 * hueAndChroma.chroma, brightness: 0.64, alpha: 1)
    }
}
