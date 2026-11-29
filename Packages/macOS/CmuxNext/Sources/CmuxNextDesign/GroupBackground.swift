public import CmuxTheme
public import CmuxNextDesignTokens

/// A sidebar group header's background and its ink, glass or solid (Lawrence 2026-11-05: "invariant: groups must
/// always have a visible bg color, groups should support both glassy and solid bgs too").
///
/// The invariant holds by construction: whatever the group's color (a palette color, a custom color, or none), the
/// theme, light or dark, and the style, the background as seen over the sidebar (``shown``) keeps at least
/// ``minimumVisibleContrast`` against the sidebar background. A group with no color draws a neutral fill, a step of
/// the theme's text color into the sidebar, never nothing. Glass paints a translucent ``fill`` that composites to the
/// same ``shown`` color over the theme's sidebar and lets the window's glass through, with a hairline ``rim`` that
/// stays visible over any desktop; solid paints ``shown`` itself.
///
/// The ground is the theme's sidebar background, opaque: what is behind a see-through window is not known here,
/// the same limit every text token has (`ThemeTokens.glyphInk`).
///
/// ```swift
/// let background = GroupBackground(tint: group.tint, strength: .band, glass: true, palette: .vibrant, tokens: tokens)
/// pill.backgroundColor = background.fill.nsColor.cgColor
/// name.textColor = background.ink.nsColor
/// ```
public nonisolated struct GroupBackground: Equatable, Sendable {
    /// How strongly the group's color shows.
    public enum Strength: String, Sendable {
        /// The header bar in the group's color (`sidebar.groupHeader` band), its ink white or near-black.
        case band
        /// A faint wash of the group's color behind a name in the theme's text color (the quieter header looks).
        case wash
    }

    /// The least WCAG contrast the background keeps against the sidebar, at rest: a fill a person can see (about
    /// #E8E8E8 on white, #2B2B2B on #1E1E1E), still calm next to the text's 4.5:1.
    public static let minimumVisibleContrast = 1.2
    /// The glass fill's opacity, raised only when the color it must show cannot be reached at it.
    public static let glassOpacity = 0.6

    /// What to paint: opaque for solid, translucent for glass.
    public let fill: ThemeRGB
    /// The background as seen over the theme's sidebar background: opaque, and the color the invariant measures.
    public let shown: ThemeRGB
    /// The one ink every glyph on the background takes.
    public let ink: ThemeRGB
    /// Glass's hairline edge; nil for solid.
    public let rim: ThemeRGB?
    /// The sidebar background the background is measured against, opaque.
    public let ground: ThemeRGB

    /// Whether this is the glass look.
    public var isGlass: Bool { rim != nil }

    /// The background for a group colored `tint` in `tokens` (`tokens.group_background`).
    ///
    /// - Parameters:
    ///   - tint: The group's color; ``GroupTint/none`` draws the neutral fill.
    ///   - strength: The header bar or the faint wash.
    ///   - glass: The glass look (true) or the solid one.
    ///   - palette: Where token colors come from (`sidebar.groupPalette`).
    ///   - wallpaper: The desktop picture's color, for the wallpaper palette.
    ///   - tokens: The theme the sidebar draws in.
    public init(tint: GroupTint, strength: Strength, glass: Bool, palette: GroupPalette, wallpaper: WallpaperTint? = nil,
                tokens: ThemeTokens) {
        let request = Request(tint: WireTint(tint), strength: strength.rawValue, glass: glass, palette: palette.rawValue,
                              wallpaper: wallpaper.map(WireWallpaper.init), theme: WireTheme(tokens))
        // The fallback (a pin without the op) is the plain sidebar: no colour, the theme's text.
        let sidebar = WireColor(tokens.sidebarBackground)
        let reply = runGroupOp("group_background", request, else: Reply(
            fill: sidebar, shown: sidebar, ink: WireColor(tokens.textPrimary), rim: nil, ground: sidebar))
        fill = reply.fill.rgb
        shown = reply.shown.rgb
        ink = reply.ink.rgb
        rim = reply.rim?.rgb
        ground = reply.ground.rgb
    }

    /// What to paint with `steps` (hover, drop: translucent state fills) laid over the background: opaque for solid;
    /// for glass, the translucent paint that shows the stepped color over the sidebar.
    ///
    /// - Parameter steps: State fills over the background, bottom first.
    /// - Returns: The color to paint.
    public func painted(over steps: [ThemeRGB]) -> ThemeRGB {
        guard !steps.isEmpty else { return fill }
        // A state step can move the bar back toward the sidebar (a darkening hover on a bar darker than it): keep it visible.
        let stepped = Self.visible(steps.reduce(shown) { $1.composited(over: $0) }, over: ground)
        return isGlass ? Self.glassFill(showing: stepped, over: ground) : stepped
    }

    /// `color`, pushed away from `ground` until it keeps ``minimumVisibleContrast``: further the way it already
    /// differs (darker stays darker, lighter stays lighter), the other way when that pole cannot get there
    /// (`tokens.group_visible`).
    ///
    /// - Parameters:
    ///   - color: The background as seen; its alpha is dropped.
    ///   - ground: The opaque sidebar background it is measured against.
    /// - Returns: An opaque color at least ``minimumVisibleContrast`` from `ground`.
    public static func visible(_ color: ThemeRGB, over ground: ThemeRGB) -> ThemeRGB {
        runGroupOp("group_visible", Pair(color: WireColor(color), ground: WireColor(ground), opacity: nil),
                   else: WireColor(color)).rgb
    }

    /// The translucent paint that composites to `shown` over `ground`: `opacity`, or the least opacity above it
    /// whose color stays in gamut (`tokens.group_glass_fill`).
    ///
    /// - Parameters:
    ///   - shown: The opaque color the paint must show over `ground`.
    ///   - ground: The opaque sidebar background.
    ///   - opacity: The opacity to paint at when `shown` can be reached at it; default ``glassOpacity``.
    /// - Returns: A translucent color whose source-over composite on `ground` is `shown`.
    public static func glassFill(showing shown: ThemeRGB, over ground: ThemeRGB, opacity: Double = glassOpacity) -> ThemeRGB {
        runGroupOp("group_glass_fill", Pair(color: WireColor(shown), ground: WireColor(ground), opacity: opacity),
                   else: WireColor(shown)).rgb
    }

    private nonisolated struct Request: Encodable, Hashable, Sendable {
        let tint: WireTint
        let strength: String
        let glass: Bool
        let palette: String
        let wallpaper: WireWallpaper?
        let theme: WireTheme
    }

    private nonisolated struct Reply: Decodable, Sendable {
        let fill: WireColor
        let shown: WireColor
        let ink: WireColor
        let rim: WireColor?
        let ground: WireColor
    }

    private nonisolated struct Pair: Encodable, Hashable, Sendable {
        let color: WireColor
        let ground: WireColor
        let opacity: Double?
    }
}
