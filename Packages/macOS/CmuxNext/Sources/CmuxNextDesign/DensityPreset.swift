public import CoreGraphics
import CmuxNextDesignTokens

/// Built-in densities share Default's proportions and keep the owner's row heights.
public nonisolated enum DensityPreset: String, Sendable, CaseIterable {
    case ultraCompact
    case compact
    case cozy
    case comfortable
    case spacious

    /// What `tokens.density_preset` (cmux-design-core `tokens/density/tokens.rs`) builds for a built-in: its name,
    /// factors and tokens, Default's sizes times one factor apart from the specified row heights (the Lucas and
    /// Lawrence decisions each size follows are on the Rust side).
    private struct Built: Decodable, Sendable {
        let scaleFactor: Double
        let omnibarScaleFactor: Double
        let tokens: DensityTokens
    }

    /// Each built-in, resolved once (a `static let`, so no cache): chrome reads ``tokens`` and the factors on every layout pass.
    private static let built: [DensityPreset: Built] = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.build()) })

    private var resolved: Built { Self.built[self] ?? build() }

    /// One `tokens.density_preset` call. A failure (a CCmuxAppFFI pin without the op) stops debug builds; Release
    /// answers Default's unscaled reference under this preset's id, so chrome still lays out.
    private func build() -> Built {
        DesignCore.value("tokens.density_preset", ["preset": rawValue], as: Built.self,
                         else: Built(scaleFactor: 1, omnibarScaleFactor: 1,
                                     tokens: DensityTokens(id: rawValue, name: rawValue, level: Self.referenceTokens.level,
                                                           fontSize: Self.referenceTokens.fontSize,
                                                           tokens: Self.referenceTokens.tokens)))
    }

    /// The size multiplier relative to Default.
    public var scaleFactor: Double { resolved.scaleFactor }

    /// Default's sizes times one factor, apart from the specified row heights.
    public var tokens: DensityTokens { resolved.tokens }

    /// The factor the browser toolbar row (the omnibar and its toolbar glyphs) scales Default's reference by: Compact's
    /// at Default (Lucas 2026-11-17: "the default omnibar should be the same as compact omnibar, we should match them
    /// exactly"), each density's own elsewhere. The toolbar buttons follow the omnibar's height. Default's bar alone is
    /// Chrome's 34 pt location bar.
    public var omnibarScaleFactor: Double { resolved.omnibarScaleFactor }

    /// The sizes ``omnibarScaleFactor`` scales: every `omnibar*` token and the toolbar glyphs beside the bar.
    static func isOmnibarToken(_ key: String) -> Bool { key.hasPrefix("omnibar") || key == "toolbarGlyphSize" }

    /// What Spacious's strip padding and omnibar row gap add to Default's times 1.2, so its half-point bar keeps whole-point rows.
    static let spaciousGapNudge: Double = 0.5
    /// Default's room above and below its location bar (Lucas 2026-11-20: "match chrome to be EXACTLY the same as chromium
    /// ... top-padding 6px bottom padding 6px"), Comfortable and Spacious that times their factor: Chrome's 6 pt (`TOOLBAR_INTERIOR_MARGIN`'s vertical inset in
    /// Chrome's layout constants), the bar's 34 pt in a 46 pt toolbar.
    static let chromeToolbarGap: Double = 6
    /// Default's strip padding: 3.5 pt above, beside and under its tabs (Lucas, #76543: measured in the density playground,
    /// was 5); Comfortable and Spacious take it times their factor. `DEFAULT_STRIP_PADDING` in cmux-design-core's
    /// `tokens/density/tokens.rs` is the value the app's tokens use; this copy matches it.
    static let defaultStripPadding: Double = 3.5

    // The unscaled reference also resolves sizes that use the legacy compact/comfortable pairs: ``DensityTokens`` reads it
    // on every layout pass, so it stays here beside the Rust port's copy (`tokens.rs` `reference_values`, pinned equal by
    // `reference_is_default_unscaled`).
    static let referenceTokens = DensityTokens(id: cozy.rawValue, name: "Default", level: 0.5, fontSize: 16,
                                               tokens: reference)

    // Default's sizes, the reference every density scales.
    private static let reference: [String: Double] = [
        "sidebarRowHeight": 28, "browserRowHeight": 30, "browserRowGap": 3, "tabStripHeight": 36,
        "tabTitleSize": 16, "sidebarTitleSize": 16, "chatEditorMin": 35,
        "sidebarContentInset": 7, "sidebarLineBoxBaseline": 1,
        "sidebarIconColumn": 16.5, "sidebarIconGap": 7,
        "tabIconSize": 16.5, "tabIconTitleGap": 7, "tabGap": 3, "tabMaxWidth": 201,
        "rowCornerRadius": 9, "tabCornerRadius": 9,
        "omnibarCornerRadius": 8 / 0.9, "omnibarPopupCornerRadius": 12, "omnibarPopupRowCornerRadius": 8,
        // Helium's toolbar at Compact (its reference, Lucas 2026-11-16): the location bar is 28 pt tall with 8 pt corners
        // (Lucas 2026-11-17: ours was 26), the reload glyph draws 14 px tall, the omnibar's
        // search glyph 12 px and its text's capitals 10 px; Default is those over Compact's 0.9. The glyphs' ink fills
        // about 0.617 (toolbar) and 0.697 (search) of their boxes, measured in HeliumToolbarSizeTests. macOS font smoothing
        // grows the capitals about 0.31 pt, so the font's own are that much under 10: the H then fills exactly 20 rows at 2x,
        // with no lit row above it (Lucas 2026-11-17: at 0.14 a 21st row lit 39% and the H read taller than 10).
        "toolbarGlyphSize": 14 / 0.9 / 0.617,
        "omnibarHeight": 28 / 0.9, "omnibarFontSize": (10 - 0.31) / 0.70459 / 0.9, "omnibarLineBoxBaseline": 1,
        "omnibarButtonSpacing": 3, "omnibarEdgeInset": 2, "omnibarFieldTrailingGap": 5,
        "omnibarTrailingPadding": 8,
        "omnibarTrailingIconSize": 18, "omnibarIconViewSize": 25, "omnibarIconSize": 12 / 0.9 / 0.697,
        // Compact's Extensions puzzle draws 16 pt of ink, measured from the first lit pixel row to the last at 2x (Lucas
        // 2026-11-18: "the extensions icon on compact should be 2px taller. its currently at 14px", "pixel perfect"): the
        // half-point side that draws exactly 32 rows is 27 pt (both edge rows 97% lit or more). The bookmark star's sides
        // are `DensityPreset::star_glyph_side` in cmux-design-core's `tokens/density/tokens.rs`.
        // The ⋮ is Helium's and Chrome's: their 3 dots on a 20 pt side, 12 pt tall and 3 pt wide.
        "omnibarExtensionsGlyphSize": 27 / 0.9, "omnibarMoreGlyphSize": 20 / 0.9,
        "omnibarIconLeading": 2, "omnibarTextGap": 5, "omnibarPopupTopOutset": 3, "omnibarPopupSideOutset": 7,
        "omnibarPopupRowGap": 2, "omnibarPopupBottomPadding": 4,
    ]
}

public extension DensityTokens {
    /// An exact font token (`tabTitleSize`, `sidebarTitleSize`, `omnibarFontSize`) at this density's body size. A
    /// built-in's tokens are exact at its own body size; a custom density made from one scales them with its own
    /// `fontSize`, so a larger body size grows the titles and the URL text with it.
    nonisolated func fontToken(_ key: String) -> CGFloat? {
        guard let raw = tokens[key] else { return nil }
        let exact = CGFloat(raw)
        guard let basedOn, let preset = DensityPreset(rawValue: basedOn) else { return exact }
        let presetBody = preset.tokens.bodySize
        return presetBody > 0 ? exact * bodySize / presetBody : exact
    }
}
