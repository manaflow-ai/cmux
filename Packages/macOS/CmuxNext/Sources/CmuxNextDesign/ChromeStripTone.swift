public import AppKit
public import CmuxTheme

/// The Classic window style's chrome tone (`chrome.stripTone` in schemas/settings/chrome-styles.json): the sidebar
/// and every pane's tab strip sit one quiet tone darker than the content, in light and dark alike, as the pre-NEXT
/// window drew them (its dark default measured content `#272823`, sidebar `#222120`, tab bar `#1E1E1E`). Only OKLCH
/// lightness moves, so the theme's hue stays, and the theme's text stays at 4.5:1 on the tone.
///
/// It is a default under `appearance.chromeStyle` classic only: an `appearance.surfaces.<surface>.color` or an
/// `appearance.twoTone` value still wins (``SurfaceBackgrounds/effective(_:tokens:)``). Design record: design-propose
/// dp-b00427d1e5 (a refined, one-step two-tone, no hue on selection).
public nonisolated enum ChromeStripTone {
    /// OKLCH lightness the tone sits below the content in dark themes.
    public static let darkStep = 0.03
    /// The same in light themes.
    public static let lightStep = 0.035

    /// Whether the tone paints `kind`: the sidebar and the tab bar, never the content.
    public static func paints(_ kind: SurfaceKind) -> Bool { kind == .sidebar || kind == .tabBar }

    /// The tone for a theme: its background one step darker, kept readable under its primary text.
    public static func color(tokens: ThemeTokens) -> ThemeRGB {
        let ground = tokens.surfaceBackground.withAlpha(1)
        let lch = ground.oklch
        let step = tokens.isDark ? darkStep : lightStep
        let tone = ThemeRGB(oklchLightness: max(lch.lightness - step, 0), chroma: lch.chroma, hue: lch.hue)
        return tone.fitted(contrast: [(tokens.textPrimary.withAlpha(1), TwoTone.textMinimum)], lighter: !tokens.isDark)
    }
}

extension Palette {
    /// The selected tab under Classic's chrome tone: the content's own colour (``paneFill``), so the tab opens into
    /// its pane from the darker strip; nil (the tab keeps ``selectionFill``) under any other style, when the strip
    /// has no fill of its own, or over a see-through window, where the content paints nothing.
    public static var stripToneSelectedTabFill: NSColor? {
        guard DesignSettings.shared.chromeStyle.stripTone, surfaceOverride(.tabBar) != nil else { return nil }
        let fill = paneFill
        return fill.alphaComponent > 0 ? fill : nil
    }
}
