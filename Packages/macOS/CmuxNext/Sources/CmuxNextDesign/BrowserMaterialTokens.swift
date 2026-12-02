public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// Google Chrome 156's default colours for browser panes, one token set (Chrome parity program,
/// 2026-12-02: "Chrome Material colors (light and dark baseline) in browser panes"; a later theme
/// decision changes `tokens.browser_material` in cmux-design-core `tokens/browser_material.rs`, the
/// one place the values live). Each property is the Chromium colour id of the same name: the
/// baseline palette, its sys tokens and the browser ids over them, blended as Chrome blends them.
///
/// Light or dark follows the theme scope (`isDark` of the scope a view draws in), so a browser
/// pane in a dark terminal theme draws Chrome's dark toolbar. Read ``current`` inside
/// `performWithTheme`, as every `Palette` token (theme-scoped).
public nonisolated struct BrowserMaterial: Decodable, Hashable, Sendable {
    /// One colour on the wire (`{r, g, b, a}`, 0...1).
    public nonisolated struct Ink: Decodable, Hashable, Sendable {
        public let r: Double, g: Double, b: Double, a: Double
        public init(_ rgb: ThemeRGB) { (r, g, b, a) = (rgb.red, rgb.green, rgb.blue, rgb.alpha) }
        public var rgb: ThemeRGB { ThemeRGB(red: r, green: g, blue: b, alpha: a) }
        public var nsColor: NSColor { rgb.nsColor }
        public var cgColor: CGColor { rgb.nsColor.cgColor }
    }

    public let dark: Bool

    // Toolbar.
    public let toolbar: Ink
    public let toolbarButtonIcon: Ink
    public let toolbarButtonIconInactive: Ink
    public let toolbarInkDropHover: Ink
    public let toolbarInkDropRipple: Ink
    public let toolbarSeparator: Ink
    public let toolbarExtensionSeparator: Ink
    public let appMenuZoomButtonBackground: Ink
    public let appMenuZoomButtonSeparator: Ink

    // Location bar.
    public let locationBarBackground: Ink
    public let locationBarBackgroundHovered: Ink
    public let locationBarBorderOnMismatch: Ink
    public let omniboxText: Ink
    public let omniboxTextDimmed: Ink
    public let omniboxSelectionBackground: Ink
    public let omniboxSelectionForeground: Ink
    public let omniboxActionIcon: Ink
    public let omniboxIconBackground: Ink
    public let omniboxIconHover: Ink
    public let omniboxIconPressed: Ink
    public let omniboxSecurityChipDangerousBackground: Ink
    public let omniboxSecurityChipText: Ink
    public let omniboxSecurityChipDangerous: Ink
    public let focusRing: Ink

    // Suggestions.
    public let resultsBackground: Ink
    public let resultsBackgroundHovered: Ink
    public let resultsHoverOverlay: Ink
    public let resultsIcon: Ink
    public let resultsUrl: Ink
    public let resultsTextDimmed: Ink
    public let resultsFocusIndicator: Ink
    public let resultsButtonBorder: Ink
    public let resultsButtonIcon: Ink
    public let resultsShadowAmbient: Ink
    public let resultsShadowKey: Ink

    // Bubbles and buttons beside the bar.
    public let downloadActive: Ink
    public let downloadRingBackground: Ink
    public let findBarBackground: Ink
    public let surface: Ink
    public let onSurface: Ink
    public let onSurfaceSubtle: Ink
    public let primary: Ink
    public let divider: Ink

    /// Chrome's colours for the active theme scope's appearance (theme-scoped).
    @MainActor public static var current: BrowserMaterial {
        (ThemeContext.active ?? ThemeScope.app.tokens).isDark ? darkSet : lightSet
    }

    /// Chrome's light or dark set.
    public static func set(dark: Bool) -> BrowserMaterial { dark ? darkSet : lightSet }

    // Constant per appearance: resolved once per process.
    private static let lightSet = resolve(dark: false)
    private static let darkSet = resolve(dark: true)

    private nonisolated struct Request: Encodable { let dark: Bool }

    /// One `tokens.browser_material` call. A pin without the op stops debug builds; Release draws the neutral set.
    private static func resolve(dark: Bool) -> BrowserMaterial {
        DesignCore.value("tokens.browser_material", Request(dark: dark), as: BrowserMaterial.self,
                         else: BrowserMaterial(neutral: dark))
    }

    /// The neutral set a stale CCmuxAppFFI pin answers with in Release: the grounds white or near black, the inks
    /// black or white, the washes the ink at Chrome's hover alpha. Never what a current build draws.
    private init(neutral dark: Bool) {
        let ground = Ink(dark ? ThemeRGB(hex: 0x3C3C3C) : ThemeRGB(hex: 0xFFFFFF)) // colour-allow: Chrome's SysBase, the stale-pin fallback
        let ink = Ink(dark ? ThemeRGB(hex: 0xFFFFFF) : ThemeRGB(hex: 0x000000)) // colour-allow: plain ink, the stale-pin fallback
        let wash = Ink(ink.rgb.withAlpha(dark ? 0.1 : 0.06))
        self.dark = dark
        (toolbar, toolbarButtonIcon, toolbarButtonIconInactive) = (ground, ink, Ink(ink.rgb.withAlpha(0.38)))
        (toolbarInkDropHover, toolbarInkDropRipple, toolbarSeparator, toolbarExtensionSeparator) = (wash, wash, wash, wash)
        (appMenuZoomButtonBackground, appMenuZoomButtonSeparator) = (ground, wash)
        (locationBarBackground, locationBarBackgroundHovered, locationBarBorderOnMismatch) = (wash, wash, wash)
        (omniboxText, omniboxTextDimmed, omniboxSelectionBackground, omniboxSelectionForeground) = (ink, ink, wash, ink)
        (omniboxActionIcon, omniboxIconBackground, omniboxIconHover, omniboxIconPressed) = (ink, ground, wash, wash)
        (omniboxSecurityChipDangerousBackground, omniboxSecurityChipText, omniboxSecurityChipDangerous) = (ink, ground, ink)
        focusRing = ink
        (resultsBackground, resultsBackgroundHovered, resultsHoverOverlay, resultsIcon) = (ground, wash, wash, ink)
        (resultsUrl, resultsTextDimmed, resultsFocusIndicator, resultsButtonBorder, resultsButtonIcon) = (ink, ink, ink, wash, ink)
        (resultsShadowAmbient, resultsShadowKey) = (wash, wash)
        (downloadActive, downloadRingBackground, findBarBackground) = (ink, wash, ground)
        (surface, onSurface, onSurfaceSubtle, primary, divider) = (ground, ink, ink, ink, wash)
    }
}
