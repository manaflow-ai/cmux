public import CmuxTheme
public import CmuxNextDesignTokens

/// A glass group header's paint, and a tab group chip's: Leo's tinted pane, held visible.
///
/// Leo's tinted glass (2026-11-05, #36225): the shared `group` surface role's veil, tinted by the group's color raised
/// in chroma (`GroupTint.glassRGB`, `sidebar.groupGlass` sets how much). A group with no color is a pane of the solid
/// bar's calm neutral (`GroupBackground`), not the theme's ink at the tint's strength. Held visible (Lawrence
/// 2026-11-05: "groups must always have a visible bg color"): when the pane, as seen over the sidebar's opaque
/// background, falls under `GroupBackground.minimumVisibleContrast` it is pushed away from the sidebar and painted at
/// the pane's own opacity, or the least above it that shows that color. Under Reduce Transparency the paint is opaque.
/// The ground is the surface the pane sits on: the sidebar's background for a header, the tab strip's chrome for a chip.
public nonisolated struct GroupGlassPaint: Equatable, Sendable {
    /// What to paint: translucent, or opaque under Reduce Transparency.
    public let fill: ThemeRGB
    /// The pane as seen over the sidebar's opaque background: the color the invariant measures.
    public let shown: ThemeRGB
    /// The ink every glyph on the pane takes, held at text contrast over ``shown``.
    public let ink: ThemeRGB

    /// The paint for a group colored `tint`, with `steps` (hover, drop, press) laid over the pane, bottom first
    /// (`tokens.group_glass_paint`).
    ///
    /// - Parameters:
    ///   - glass: How strongly the color tints the role's veil (`sidebar.groupGlass`); the solid bar's choice tints as vivid.
    ///   - ground: The opaque surface under the pane; nil is the sidebar's background.
    @MainActor public init(tint: GroupTint, palette: GroupPalette, glass: SidebarGroupGlass, tokens: ThemeTokens,
                           ground: ThemeRGB? = nil, steps: [ThemeRGB] = [], opaque: Bool) {
        // The veil and the tint's wallpaper and gradient are the app's state, read here and handed to the rules.
        let role = FloatingGlassStyle.group.look(isDark: tokens.isDark)
        let veil = ThemeRGB(red: role.veil.white, green: role.veil.white, blue: role.veil.white, alpha: role.veil.alpha)
        let request = Request(
            tint: WireTint(tint), palette: palette.rawValue, glass: glass.rawValue, theme: WireTheme(tokens),
            ground: ground.map(WireColor.init), steps: steps.map(WireColor.init), opaque: opaque, veil: WireColor(veil),
            wallpaper: GroupTint.wallpaper.map(WireWallpaper.init),
            gradient: DesignSettings.shared.sidebarSections.groupGradient.rawValue)
        // The fallback (a pin without the op) is the bare pane: the surface under it, the theme's text.
        let under = WireColor(ground ?? tokens.sidebarBackground)
        let reply = runGroupOp("group_glass_paint", request, else: Reply(
            fill: under, shown: under, ink: WireColor(tokens.textPrimary)))
        fill = reply.fill.rgb
        shown = reply.shown.rgb
        ink = reply.ink.rgb
    }

    private nonisolated struct Request: Encodable, Hashable, Sendable {
        let tint: WireTint
        let palette: String
        let glass: String
        let theme: WireTheme
        let ground: WireColor?
        let steps: [WireColor]
        let opaque: Bool
        let veil: WireColor
        let wallpaper: WireWallpaper?
        let gradient: String
    }

    private nonisolated struct Reply: Decodable, Sendable {
        let fill: WireColor
        let shown: WireColor
        let ink: WireColor
    }
}
