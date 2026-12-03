import SwiftUI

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
}
