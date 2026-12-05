public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// A group color drawn in a ``ColorStyle``'s palette (``ColorStylePalette``), and the inks the styles derive from it.
/// The palette changes how a stored token looks, never the token, so switching styles recolors every row and tab
/// in place.
extension GroupColor {
    /// The token in `palette`, opaque, for `tokens`' light or dark variant.
    ///
    /// - Parameters:
    ///   - palette: The style's palette.
    ///   - tokens: The theme the mark draws in (its light or dark side, and its sidebar for the fitted palettes).
    /// - Returns: The mark's color.
    nonisolated public func styleRGB(_ palette: ColorStylePalette, tokens: ThemeTokens) -> ThemeRGB {
        let dark = tokens.isDark
        switch palette {
        case .app:
            return swatchRGB(tokens).withAlpha(1)
        case .vivid:
            // The swatch's chroma raised a quarter (OKLCH, same lightness and hue): a thin wash of it stays a color.
            let lch = swatchRGB(tokens).withAlpha(1).oklch
            return ThemeRGB(oklchLightness: lch.lightness, chroma: min(0.32, lch.chroma * 1.25), hue: lch.hue)
        case .pastel:
            // One lightness and one low chroma for every hue, so no pastel is louder than its neighbor, then only its
            // lightness moved to 3:1 on the sidebar (a light pastel on light glass measured 1.5:1, too faint to name
            // the color; dark already stands at 7:1 and does not move).
            let lch = swatchRGB(tokens).withAlpha(1).oklch
            let chroma = self == .grey ? 0 : (dark ? 0.07 : 0.085)
            return ThemeRGB(oklchLightness: dark ? 0.76 : 0.82, chroma: chroma, hue: lch.hue)
                .fitted(contrast: [(on: Self.ground(tokens), minimum: ThemeTokens.minimumMarkContrast)], lighter: dark)
        case .finder:
            return ThemeRGB(hex: Self.finderHex[self].map { dark ? $0.dark : $0.light } ?? 0x8E8E93)
        case .accessible:
            // Okabe–Ito, its lightness moved (hue and chroma kept) until it stands 3:1 from the sidebar: WCAG 1.4.11
            // for a mark that carries meaning.
            let base = ThemeRGB(hex: Self.okabeItoHex[self] ?? 0x999999)
            return base.fitted(contrast: [(on: Self.ground(tokens), minimum: ThemeTokens.minimumMarkContrast)], lighter: dark)
        }
    }

    /// The token as a line of text: ``styleRGB(_:tokens:)`` with its lightness moved until it reads at
    /// `minimum` (WCAG 2) on every one of `surfaces`. Only lightness moves, so the hue still names the color.
    nonisolated public func textRGB(_ palette: ColorStylePalette, tokens: ThemeTokens, on surfaces: [ThemeRGB],
                                    minimum: Double = 4.5) -> ThemeRGB {
        styleRGB(palette, tokens: tokens).fitted(contrast: surfaces.map { (on: $0, minimum: minimum) }, lighter: tokens.isDark)
    }

    /// The opaque surface a sidebar row sits on: the sidebar over the window.
    nonisolated public static func ground(_ tokens: ThemeTokens) -> ThemeRGB {
        tokens.sidebarBackground.composited(over: tokens.windowBackground.withAlpha(1)).withAlpha(1)
    }

    /// The opaque surface a tab in the strip sits on: the chrome over the window.
    nonisolated public static func chromeGround(_ tokens: ThemeTokens) -> ThemeRGB {
        tokens.chromeBackground.composited(over: tokens.windowBackground.withAlpha(1)).withAlpha(1)
    }

    /// Every surface a colored title can sit on over `ground`: the bare ground, hovered, multi-selected and selected.
    /// A title fitted on all of them keeps one color through every state, at the contrast it promises on each.
    nonisolated public static func titleSurfaces(_ tokens: ThemeTokens, over ground: ThemeRGB) -> [ThemeRGB] {
        [ground] + [tokens.hoverFill, tokens.secondarySelectionFill, tokens.selectionFill].map { $0.composited(over: ground).withAlpha(1) }
    }

    /// ``styleRGB(_:tokens:)`` in the active theme scope (the app theme outside one).
    public func styleColor(_ palette: ColorStylePalette) -> NSColor {
        styleRGB(palette, tokens: ThemeContext.active ?? ThemeScope.app.tokens).nsColor
    }

    /// Where a colored mark sits: a sidebar row (and the vertical tab list), or a tab in the strip.
    public nonisolated enum StyleSurface: Sendable {
        case sidebar
        case chrome

        nonisolated func ground(_ tokens: ThemeTokens) -> ThemeRGB {
            switch self {
            case .sidebar: GroupColor.ground(tokens)
            case .chrome: GroupColor.chromeGround(tokens)
            }
        }
    }

    /// The color as a title in the active theme scope: fitted to 4.5:1 on `surface` and every state fill over it
    /// (``titleSurfaces(_:over:)``), so it keeps one color as the row or tab changes state.
    public func titleColor(_ palette: ColorStylePalette, on surface: StyleSurface) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        return textRGB(palette, tokens: tokens, on: Self.titleSurfaces(tokens, over: surface.ground(tokens))).nsColor
    }

    /// The opaque fill under a mark on `surface` in its state, in the active theme scope: a ring of it around a dot
    /// separates the dot from the icon it sits on.
    public static func stateFill(on surface: StyleSurface, selected: Bool, hovered: Bool) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let ground = surface.ground(tokens)
        let state = selected ? tokens.selectionFill : hovered ? tokens.hoverFill : nil
        return (state.map { $0.composited(over: ground) } ?? ground).withAlpha(1).nsColor
    }

    /// macOS's system colors, the ones Finder's tags draw, light and dark.
    nonisolated private static let finderHex: [GroupColor: (light: UInt32, dark: UInt32)] = [
        .grey: (0x8E8E93, 0x98989D), .red: (0xFF3B30, 0xFF453A), .orange: (0xFF9500, 0xFF9F0A),
        .yellow: (0xFFCC00, 0xFFD60A), .green: (0x34C759, 0x30D158), .cyan: (0x32ADE6, 0x64D2FF),
        .blue: (0x007AFF, 0x0A84FF), .purple: (0xAF52DE, 0xBF5AF2), .pink: (0xFF2D55, 0xFF375F),
    ]

    /// Okabe & Ito's palette (2008), told apart with protanopia, deuteranopia and tritanopia; purple, which the set
    /// lacks, is a violet kept apart from its blue and reddish purple.
    nonisolated private static let okabeItoHex: [GroupColor: UInt32] = [
        .grey: 0x999999, .red: 0xD55E00, .orange: 0xE69F00, .yellow: 0xF0E442, .green: 0x009E73,
        .cyan: 0x56B4E9, .blue: 0x0072B2, .purple: 0x7E57C2, .pink: 0xCC79A7,
    ]
}
