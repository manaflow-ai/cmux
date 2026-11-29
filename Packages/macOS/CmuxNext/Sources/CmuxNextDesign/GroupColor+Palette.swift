public import CmuxTheme
public import CmuxNextDesignTokens

/// A group color token drawn from a group palette (`sidebar.groupPalette`, ``GroupPalette``), and the color a new
/// group takes from it. The rules are cmux-design-core's (`tokens.group_*`); this is their Swift face.
extension GroupColor {
    /// The order new groups take their colors, each far in hue from the one before, so groups made one after
    /// another never sit in two near colors. No grey and no blue: an app-picked blue would read as the unread dot
    /// beside it (Leo 2026-11-06, an orange group over blue dots: "These colors aren't complementary").
    nonisolated public static let paletteOrder: [GroupColor] =
        runGroupOp("group_palette_order", [String: String](),
                   else: GroupColor.allCases.filter { $0 != .grey && $0 != .blue })

    /// The color a new group takes: of ``paletteOrder``, the one the fewest `existing` groups have, the earlier on a
    /// tie. A custom color or no color counts for none (`tokens.group_automatic`).
    /// - Parameter existing: The colors of the groups there are now.
    public nonisolated static func automatic(existing: [GroupTint]) -> GroupColor {
        runGroupOp("group_automatic", ["existing": existing.map(WireTint.init)], else: GroupColor.purple)
    }

    /// The token's color in `palette`, in `tokens`' light or dark variant (`tokens.group_palette_rgb`).
    /// - Parameters:
    ///   - palette: The palette (glass draws vibrant).
    ///   - tokens: The theme the sidebar draws in.
    ///   - wallpaper: The desktop picture's color; nil draws the wallpaper palette as vibrant.
    ///   - gradient: The gradient palette's gradient. A sidebar group under it takes the color at its place in the list
    ///     (the sidebar's drawn tints); a token drawn on its own takes its place in ``paletteOrder``.
    /// - Returns: The color for lines, dots and tinted glass.
    nonisolated public func paletteRGB(_ palette: GroupPalette, tokens: ThemeTokens, wallpaper: WallpaperTint?,
                                       gradient: GroupGradient = .sunset) -> ThemeRGB {
        let request = PaletteRequest(color: self, palette: palette.rawValue, theme: WireTheme(tokens),
                                     wallpaper: wallpaper.map(WireWallpaper.init), gradient: gradient.rawValue)
        return runGroupOp("group_palette_rgb", request, else: WireColor(rgb(.swatch, dark: tokens.isDark))).rgb
    }

    /// The palette's eight colors in ``paletteOrder`` then blue: what its marble in the group editor blends. The
    /// gradient palette's are eight steps down its gradient (`tokens.group_marble`).
    nonisolated public static func marble(_ palette: GroupPalette, tokens: ThemeTokens, wallpaper: WallpaperTint?,
                                          gradient: GroupGradient = .sunset) -> [ThemeRGB] {
        let request = PaletteRequest(color: nil, palette: palette.rawValue, theme: WireTheme(tokens),
                                     wallpaper: wallpaper.map(WireWallpaper.init), gradient: gradient.rawValue)
        return runGroupOp("group_marble", request, else: [WireColor]()).map(\.rgb)
    }

    /// The pictorial palette's color at `place` (0 the top of the picture, 1 the bottom): the band there, its hue kept,
    /// lifted to the lightness and chroma group colors draw at, so a dark or dull stretch of the picture still reads as
    /// that stretch's color. A band with almost no color stays a grey (`tokens.group_pictorial_rgb`).
    /// - Parameters:
    ///   - bands: The picture's bands, top first (`WallpaperTint.bands`).
    ///   - place: Where the group sits in the list, 0...1.
    nonisolated public static func pictorialRGB(_ bands: [WallpaperTint], at place: Double) -> ThemeRGB {
        runGroupOp("group_pictorial_rgb", PictorialRequest(bands: bands.map(WireWallpaper.init), place: place),
                   else: WireColor.neutral).rgb
    }

    private nonisolated struct PaletteRequest: Encodable, Hashable, Sendable {
        let color: GroupColor?
        let palette: String
        let theme: WireTheme
        let wallpaper: WireWallpaper?
        let gradient: String
    }

    private nonisolated struct PictorialRequest: Encodable, Hashable, Sendable {
        let bands: [WireWallpaper]
        let place: Double
    }
}
