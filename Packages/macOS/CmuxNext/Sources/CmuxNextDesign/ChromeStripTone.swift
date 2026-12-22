public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// The Classic window style's chrome tone (`chrome.stripTone` in schemas/settings/chrome-styles.json): the sidebar
/// and every pane's tab strip sit one quiet tone darker than the content, in light and dark alike, as the pre-NEXT
/// window drew them (its dark default measured content `#272823`, sidebar `#222120`, tab bar `#1E1E1E`). Only OKLCH
/// lightness moves, so the theme's hue stays, and the theme's text stays at 4.5:1 on the tone.
///
/// It is a default under `appearance.chromeStyle` classic only: an `appearance.surfaces.<surface>.color` or an
/// `appearance.twoTone` value still wins (``SurfaceBackgrounds/effective(_:tokens:)``). Design record: design-propose
/// dp-b00427d1e5 (a refined, one-step two-tone, no hue on selection).
extension ThemeTokens {
    /// OKLCH lightness the chrome tone sits below the content in dark themes.
    public nonisolated static let chromeStripDarkStep = 0.03
    /// The same in light themes.
    public nonisolated static let chromeStripLightStep = 0.035

    /// The chrome tone for this theme: its background one step darker, kept readable under its primary text.
    public nonisolated var chromeStripTone: ThemeRGB {
        let ground = surfaceBackground.withAlpha(1)
        let lch = ground.oklch
        let step = isDark ? Self.chromeStripDarkStep : Self.chromeStripLightStep
        let tone = ThemeRGB(oklchLightness: max(lch.lightness - step, 0), chroma: lch.chroma, hue: lch.hue)
        return tone.fitted(contrast: [(textPrimary.withAlpha(1), TwoTone.textMinimum)], lighter: !isDark)
    }
}

extension SurfaceBackgrounds {
    /// These backgrounds under `style`: its chrome tone on (Classic, ``ChromeStyle/stripTone``) or off. The window's
    /// scope takes the file's `appearance.surfaces` and `appearance.twoTone` this way (`TerminalThemeSetting`).
    public nonisolated func toned(by style: ChromeStyle) -> SurfaceBackgrounds {
        var backgrounds = self
        backgrounds.stripTone = style.stripTone
        return backgrounds
    }
}

extension SurfaceKind {
    /// Whether the Classic chrome tone paints this surface: the sidebar and the tab bar, never the content.
    public nonisolated var takesChromeStripTone: Bool { self == .sidebar || self == .tabBar }
}

extension ChromeStyle {
    /// The tab row divider's strength the window style sets outright (``Metrics/tabRowDividerStrength``): Classic's
    /// tab bar is its own strip, so a full hairline parts it from the content; nil under every other style.
    public nonisolated var tabRowDivider: CGFloat? { stripTone ? 1 : nil }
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
