public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// A workspace group's color (cx-25az): one of the group palette tokens, a
/// custom color a person picked, or no color at all. The wire form is the
/// token's raw value, `#RRGGBB`, or `none`, the shapes the daemon stores for
/// a group color.
public nonisolated enum GroupTint: Hashable, Sendable {
    case palette(GroupColor)
    case custom(ThemeRGB)
    /// No color (Lawrence 2026-10-22: "need to be able to remove all workspace colors"): the
    /// header draws in the sidebar's own colors: a neutral background (``GroupBackground``, Lawrence 2026-11-05:
    /// groups always have a visible background) and no colored dot.
    case none

    /// The wire form of ``none``. A group with no stored color draws as this too: a group shows a
    /// color only when a person picked one (Leo 2026-10-31).
    public static let noneWire = "none"

    /// A token, `#RRGGBB` or `none`; nil for anything else.
    public init?(wire: String) {
        if wire == Self.noneWire {
            self = .none
        } else if let token = GroupColor(rawValue: wire) {
            self = .palette(token)
        } else if wire.hasPrefix("#"), let rgb = ThemeRGB(cssHex: wire) {
            self = .custom(rgb.withAlpha(1))
        } else {
            return nil
        }
    }

    /// A color from the system color panel (its hex field included), in sRGB.
    public init?(picked color: NSColor) {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        self = .custom(ThemeRGB(red: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent))
    }

    public var wire: String {
        switch self {
        case let .palette(token): token.rawValue
        case let .custom(rgb): rgb.withAlpha(1).description
        case .none: Self.noneWire
        }
    }

    /// Whether this is no color.
    public var isNone: Bool { self == .none }

    /// The palette token, grey for a custom color or no color.
    public var token: GroupColor {
        if case let .palette(token) = self { token } else { .grey }
    }

    /// The members' line and the editors' swatches: a custom color is kept
    /// readable over the sidebar.
    @MainActor public var headerFill: NSColor {
        switch self {
        case let .palette(token): token.headerFill
        case let .custom(rgb): Self.readable(rgb).nsColor
        case .none: .clear
        }
    }

    /// The solid group header chip (cx-qno.22): its rest color and the one
    /// ink every glyph on it takes (`ThemeTokens.chip`), in the active scope.
    /// The ink is white or near-black, whichever reads better on the color
    /// (cg-design-judge 2026-10-14: the theme's text color read grey on a dark
    /// green header).
    @MainActor public var headerChip: (fill: ThemeRGB, ink: ThemeRGB) {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        // No color: no bar at all (clear), its ink the sidebar's text. An opaque sidebarBackground here drew the
        // theme's own color as a solid bar over a translucent sidebar (Leo 2026-11-02: "THE GROUP COLOUR SOMEHOW
        // BEING THE THEME COLOUR???").
        if isNone { return (tokens.sidebarBackground.withAlpha(0), tokens.textPrimary) }
        let color = switch self {
        case let .palette(token): token.headerRGB(tokens)
        case let .custom(rgb): Self.readable(rgb)
        case .none: tokens.sidebarBackground.withAlpha(0)
        }
        return tokens.chip(color, inks: .onColor)
    }

    /// The group's color where it draws as a line or dot, in the active scope: a token drawn from `palette`
    /// (`GroupColor.paletteRGB`; the wallpaper palette follows the desktop picture); a custom color stays as it is.
    @MainActor public func lineRGB(palette: GroupPalette) -> ThemeRGB {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return switch self {
        case let .palette(token): token.paletteRGB(palette, tokens: tokens, wallpaper: Self.wallpaper,
                                                  gradient: DesignSettings.shared.sidebarSections.groupGradient)
        case let .custom(rgb): Self.readable(rgb)
        // No color: a line and dot nobody sees.
        case .none: tokens.sidebarBackground.withAlpha(0)
        }
    }

    /// `lineRGB(palette:)` as a color.
    @MainActor public func lineColor(palette: GroupPalette) -> NSColor { lineRGB(palette: palette).nsColor }

    /// The desktop picture's color the wallpaper palette follows; nil before it is sampled.
    @MainActor static var wallpaper: WallpaperTint? { DesignSettings.shared.groupWallpaperTint }

    /// The solid header bar and its ink (`headerChip`); a palette other than vibrant washes its color into the
    /// sidebar, as a custom color's chip does.
    @MainActor public func headerChip(palette: GroupPalette) -> (fill: ThemeRGB, ink: ThemeRGB) {
        guard palette.drawn != .vibrant, case .palette = self else { return headerChip }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let wash = tokens.sidebarBackground.withAlpha(1).mixed(toward: lineRGB(palette: palette), tokens.isDark ? 0.34 : 0.26)
        return tokens.chip(wash)
    }

    /// A sidebar group's members' line under the solid band: the band's rest color as seen (``GroupBackground/shown``,
    /// Leo 2026-10-19), so bar and line read as one group. No color: the band's neutral fill, as visible as the bar
    /// (Lawrence 2026-11-05: groups always have a visible background). Under the glass band the line takes the pane's
    /// own paint instead (the sidebar's `GroupGlassPaint`).
    ///
    /// - Parameter palette: Where token colors come from (`sidebar.groupPalette`).
    /// - Returns: The color to paint the line.
    @MainActor public func lineFill(palette: GroupPalette) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return GroupBackground(tint: self, strength: .band, glass: false, palette: palette, wallpaper: Self.wallpaper, tokens: tokens).shown.nsColor
    }

    /// A faint wash of the group's color over the sidebar, behind a name in primary ink.
    @MainActor public func headerWash(palette: GroupPalette) -> ThemeRGB {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        if isNone { return tokens.sidebarBackground.withAlpha(0) } // no color: no wash
        return tokens.sidebarBackground.withAlpha(1).mixed(toward: lineRGB(palette: palette), tokens.isDark ? 0.14 : 0.10)
    }

    /// A tab group chip's fill in the active scope (`GroupColor.chipFill`); a custom color is
    /// washed into the sidebar so the name stays primary text.
    @MainActor public var chipFill: NSColor {
        switch self {
        case let .palette(token): return token.chipFill
        case let .custom(rgb):
            let tokens = ThemeContext.active ?? ThemeScope.app.tokens
            return tokens.sidebarBackground.withAlpha(1).mixed(toward: Self.readable(rgb), tokens.isDark ? 0.34 : 0.26).nsColor
        case .none:
            return .clear
        }
    }

    /// The group's color for tinted glass (Leo 2026-11-05: "We can afford to put glass here ... still keeping the
    /// colors, it's just, like, but just make it glassier"): its line color with its chroma raised by `vividness`
    /// (each channel pushed away from the color's grey), so a translucent wash of it reads vibrant over a busy
    /// backdrop instead of muddy. No color: the theme's ink, untinted glass (`tokens.group_glass_rgb`).
    @MainActor public func glassRGB(palette: GroupPalette, vividness: Double = 1.3) -> ThemeRGB {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let request = GlassRequest(
            tint: WireTint(self), palette: palette.rawValue, theme: WireTheme(tokens),
            wallpaper: Self.wallpaper.map(WireWallpaper.init),
            gradient: DesignSettings.shared.sidebarSections.groupGradient.rawValue, vividness: vividness)
        return runGroupOp("group_glass_rgb", request, else: WireColor(tokens.textPrimary)).rgb
    }

    private nonisolated struct GlassRequest: Encodable, Hashable, Sendable {
        let tint: WireTint
        let palette: String
        let theme: WireTheme
        let wallpaper: WireWallpaper?
        let gradient: String
        let vividness: Double
    }

    /// The custom color as the person picked it (the color panel starts there).
    public var picked: NSColor? {
        if case let .custom(rgb) = self { rgb.nsColor } else { nil }
    }

    @MainActor private static func readable(_ rgb: ThemeRGB) -> ThemeRGB {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return ThemeTokens.readable(rgb.withAlpha(1), over: tokens.sidebarBackground, minimum: ThemeTokens.minimumMarkContrast)
    }
}
