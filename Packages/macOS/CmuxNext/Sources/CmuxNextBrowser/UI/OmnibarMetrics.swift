public import CoreGraphics
public import CmuxNextDesign

/// The omnibar's sizes at one density (https://github.com/manaflow-ai/cmux/issues/28734): the bar,
/// its text, the toolbar buttons beside it and their icons. The bar and the buttons are the window's
/// one chrome row, a sidebar workspace row and a tab pill tall (`Metrics.chromeRowHeight`; Lawrence
/// 2026-11-09): 24 pt at Standard (the `compact` preset, level 0, the default) and 32 at Comfortable,
/// with 14 and 15 pt text (`TypeScale.field` to `TypeScale.title`), 13 pt chip icons, 18 pt trailing
/// icons, and toolbar glyphs whose ink is a tab icon's side (14 and 16 pt). Other densities sit on the
/// same line by their level (`DensityTokens.resolve`), and the text fits the row: Ultra-compact's
/// 20 pt row draws 11 pt text. A custom density's `fontSize` scales the text with the rest of the
/// chrome.
///
/// `browser.omnibar.height` and `browser.omnibar.fontSize` (`OmnibarGlassAppearance`) override the
/// bar height and text size; unset, they follow density. The bar is never shorter than its text
/// needs (`minimumBarHeight`), so no override clips the URL, the page-info chip or a suggestion row.
/// Pure, so the rules are tested with fixed numbers.
public nonisolated struct OmnibarMetrics: Equatable, Sendable {
    /// The bar's height, and each suggestion row's.
    public var barHeight: CGFloat
    /// The URL text, page-info chip text and suggestion rows.
    public var fontSize: CGFloat
    /// The square toolbar buttons (back, forward, reload, extensions).
    public var buttonSize: CGFloat
    /// The page-info chip and suggestion row icons.
    public var iconPointSize: CGFloat
    /// The toolbar buttons' icons.
    public var toolbarIconSize: CGFloat
    /// The star and other trailing address-bar icons.
    public var trailingIconSize: CGFloat
    /// The Extensions puzzle's drawing side: a density's `omnibarExtensionsGlyphSize` (Compact's 27 pt draws 16 pt of
    /// ink), else `toolbarIconSize`; never past its button.
    public var extensionsIconSize: CGFloat
    /// The bookmark star's drawing side: a density's `omnibarStarGlyphSize` (Compact's 23.5 pt draws 13.5 pt of ink, Default's
    /// 28 pt 16), else `toolbarIconSize`. Its ink (`starInkRatio` of the side) stays inside its plate (`starPlateSize`);
    /// the side's clear margin may pass it.
    public var starIconSize: CGFloat
    /// The star's button and hover plate: Helium's, a square the bar's height less its edge inset on each side (24 pt on
    /// Compact's 28 pt bar; Lucas 2026-11-18: "match it 1:1"), or a density's `omnibarStarPlateSize` (Default's 28 pt,
    /// Compact's padding around its 16 pt star) less what the bar is shorter than the density's own `omnibarHeight`.
    public var starPlateSize: CGFloat
    /// Explicit box sizes for the 45%-ink omnibar and toolbar glyph table (nil on pure token callers).
    public var moreIconSize: CGFloat?
    public var chipIconSize: CGFloat?
    public var annotateIconSize: CGFloat?
    /// The rounded Chromium bookmark star has 12.33 units of ink height on its 24-unit grid.
    public static let starInkRatio: CGFloat = 12.33 / 24

    /// `browser.omnibar.height`'s allowed range in points (the settings row's range,
    /// `BrowserOmnibarSetting.heightRange`; `OmnibarDensityTests` keeps the two equal).
    public static let heightRange: ClosedRange<Double> = 20...56
    /// `browser.omnibar.fontSize`'s allowed range in points (`BrowserOmnibarSetting.fontSizeRange`).
    public static let fontSizeRange: ClosedRange<Double> = 10...24
    /// Space the bar keeps above and below its text line together: the page-info chip's 2 pt inset on
    /// each side, then 1 pt of the chip's own padding, so a 24 pt row holds 14 pt text.
    static let textClearance: CGFloat = 6

    /// The metrics at `tokens`, with the user's overrides (each clamped into its range).
    /// `textScale` is the caller's live Interface Size multiplier; pure callers keep reference sizes.
    /// - Parameters:
    ///   - rowHeight: The chrome row the bar and buttons take; nil uses the density's
    ///     (``DensityTokens/toolbarButtonSize``), without the sidebar's extra height.
    ///   - glyphSide: The toolbar glyphs' side; nil uses the density's (``DensityTokens/toolbarGlyphSize``).
    ///   - buttonSide: The toolbar buttons' side, even past the row's height; nil uses the density's `omnibarButtonSize`
    ///     (at most the row's height), else the row's height.
    public init(tokens: DensityTokens, height: Double? = nil, fontSize: Double? = nil, textScale: CGFloat = 1,
                rowHeight: CGFloat? = nil, glyphSide: CGFloat? = nil, buttonSide: CGFloat? = nil) {
        let row = rowHeight ?? tokens.toolbarButtonSize
        let requested = height.flatMap { $0.isFinite ? CGFloat(Self.clamp($0, Self.heightRange).rounded()) : nil } ?? row
        // A built-in density's text fits the bar's line (Ultra-compact's 20 pt row draws 11 pt text,
        // whole points), its own `fontSize` too, so the bar stays the tab's height (Lawrence 2026-11-11:
        // "omnibar height should be same as tabbar tab height"). A custom density's `fontSize` and
        // Interface Size are the user's: the bar grows for them instead (`minimumBarHeight`).
        // The URL text is the density's body text: 14 pt at Default and Comfortable, Helium's and Chrome's address
        // bar (Lawrence 2026-11-13: their font sizes; Lucas 2026-11-13: the ChatGPT app's 14 pt body).
        var levelFont = tokens.bodySize
        if tokens.fontSize == nil || tokens.isBuiltIn {
            levelFont = min(levelFont, max(CGFloat(Self.fontSizeRange.lowerBound), ((requested - Self.textClearance) / 1.25).rounded(.down)))
        }
        // A density's own URL text size (`omnibarFontSize`, Spacious's 20 pt; Lucas 2026-11-16), else its body text.
        let densityFont = (tokens.fontToken("omnibarFontSize") ?? levelFont) * textScale
        let font = fontSize.flatMap { $0.isFinite ? CGFloat(Self.clamp($0, Self.fontSizeRange).rounded()) : nil } ?? densityFont
        barHeight = max(requested, Self.minimumBarHeight(fontSize: font))
        self.fontSize = font
        // The side the caller gives (the chrome's: a tab's height, as the tab bar's ⋮ above the toolbar's; Lawrence
        // 2026-11-23), which the toolbar row grows to hold (`OmnibarStyle.rowContentHeight`); else a density's own button
        // side (Default's Compact 28 pt on its 34 pt bar), else the row's height (Helium's `kToolbarButtonHeight`).
        buttonSize = buttonSide ?? min(row, tokens.tokens["omnibarButtonSize"].map { CGFloat($0) } ?? row)
        // The chip is the bar less 2 pt on each side. Its glyph draws at `iconRowSize`, about 1.2
        // times this point size (13 -> 16 at Standard), and keeps 2 pt inside the chip, so a short
        // bar shrinks it (a suggestion row centers the glyph on the chip's center).
        // Default's omnibar is Compact's (`DensityPreset.omnibarScaleFactor`), so its level-based sizes are Compact's too.
        let levelTokens = tokens.isBuiltIn && tokens.id == DensityPreset.cozy.rawValue ? DensityPreset.compact.tokens : tokens
        iconPointSize = min(levelTokens.resolve(compact: 13, comfortable: 15), ((barHeight - 8) / 1.2).rounded(.down))
        toolbarIconSize = min(glyphSide ?? tokens.toolbarGlyphSize, buttonSize)
        // A density's `omnibarTrailingIconSize` (Helium's `kLocationBarTrailingIconSize` 18, Chrome's 20).
        trailingIconSize = min(tokens.tokens["omnibarTrailingIconSize"].map { CGFloat($0) } ?? tokens.resolve(compact: 18, comfortable: 20), barHeight - 6)
        extensionsIconSize = min(tokens.tokens["omnibarExtensionsGlyphSize"].map { CGFloat($0) } ?? toolbarIconSize, buttonSize)
        // A density's plate is for the density's own bar (Default's 28 pt on `omnibarHeight` 34: 3 pt from the bar's top
        // and bottom). A shorter bar (a tab tall: Default's 30 pt) keeps that gap: 24 pt. At 28 pt the plate filled
        // the bar, and the pointer's plate and the star's had no room side by side (Lucas 2026-12-05).
        let shorter = max(0, (tokens.tokens["omnibarHeight"].map { CGFloat($0) } ?? barHeight) - barHeight)
        starPlateSize = min(barHeight, max(0, tokens.tokens["omnibarStarPlateSize"].map { CGFloat($0) - shorter }
            ?? barHeight - 2 * (tokens.tokens["omnibarEdgeInset"].map { CGFloat($0) } ?? 2)))
        starIconSize = min(tokens.tokens["omnibarStarGlyphSize"].map { CGFloat($0) } ?? toolbarIconSize,
                           starPlateSize / Self.starInkRatio)
    }

    /// The shortest bar that holds a line of `fontSize` text with `textClearance` around it. The
    /// system font's line is under 1.25 times its size, so this never cuts a glyph.
    public static func minimumBarHeight(fontSize: CGFloat) -> CGFloat {
        (fontSize * 1.25).rounded(.up) + textClearance
    }

    /// The metrics chrome draws now: the active density and cmux.json's overrides. Reading it in
    /// an Observation-tracked scope (`DensityBinding`) re-applies on a density or override change.
    /// Kept until one of those changes (`OmnibarGlassAppearance.metricsMemo`): a browser pane's layout reads it about
    /// ten times, on every pane at every step of a live window resize. A scoped appearance
    /// (`OmnibarGlassAppearance.$scoped`) is read fresh, as the memo reads a scoped density.
    @MainActor public static var current: OmnibarMetrics {
        guard OmnibarGlassAppearance.scoped == nil else { return derived }
        return OmnibarGlassAppearance.shared.metricsMemo.value { derived }
    }

    /// ``current`` derived afresh from the density, Interface Size and cmux.json's overrides.
    @MainActor static var derived: OmnibarMetrics {
        let overrides = OmnibarGlassAppearance.current
        // The field is a tab tall with the tab title's size, in the tab row (the compact layout) and in its own row
        // under the tabs (Lucas 2026-12-04: "for separate ... the search bar is the same height as the new tab and
        // also the same font size"; Default drew a 34 pt bar with 14 pt text under 30 pt tabs).
        let height = overrides.height ?? Double(Metrics.tabHeight)
        let fontSize = overrides.fontSize ?? Double(Typography.tabTitleSize(Metrics.tokens) * Typography.userScale)
        var metrics = OmnibarMetrics(tokens: Metrics.tokens, height: height, fontSize: fontSize,
                              textScale: Typography.userScale, rowHeight: Metrics.tokens.tokens["omnibarHeight"].map { Metrics.scale(CGFloat($0)) } ?? Metrics.tabHeight, glyphSide: Metrics.toolbarGlyphSize,
                              buttonSide: Metrics.tabBarControlSide)
        // Exact, where the rules above round to whole points: Compact's and Spacious's tab title is a half point off one.
        // A text size the person set keeps the room it needs: the bar grows past the tab for it.
        if overrides.height == nil { metrics.barHeight = max(Metrics.tabHeight, overrides.fontSize == nil ? 0 : Self.minimumBarHeight(fontSize: metrics.fontSize)) }
        if overrides.fontSize == nil { metrics.fontSize = Typography.tabTitle.pointSize }
        // Apply the per-density 45%-ink icon box table while keeping custom row-height and icon-size edits live.
        let (preset, iconTable) = ToolbarIconTable.forDensity(Metrics.tokens)
        let baseToolbarGlyph = Metrics.scale(preset.tokens.toolbarGlyphSize)
        let toolbarScale = baseToolbarGlyph > 0 ? Metrics.toolbarGlyphSize / baseToolbarGlyph : 1
        let toolbarBox = min(Metrics.scale(iconTable.toolbar) * toolbarScale, metrics.buttonSize)
        metrics.toolbarIconSize = toolbarBox
        metrics.extensionsIconSize = toolbarBox
        metrics.moreIconSize = toolbarBox
        let baseTabIcon = Metrics.scale(CGFloat(preset.tokens.tokens["tabIconSize"] ?? 16.5))
        let chipScale = baseTabIcon > 0 ? Metrics.tabIconSize / baseTabIcon : 1
        metrics.chipIconSize = min(Metrics.scale(iconTable.chip) * chipScale, metrics.barHeight)
        let plateHeight = min(metrics.barHeight, Metrics.tabHeight)
        metrics.starPlateSize = min(plateHeight, max(0, plateHeight - 2 * Metrics.scale(2)))
        metrics.annotateIconSize = min(Metrics.scale(iconTable.annotate), metrics.starPlateSize)
        metrics.starIconSize = min(Metrics.scale(iconTable.star), metrics.starPlateSize / Self.starInkRatio)
        return metrics
    }

    /// Per-density icon box table targeting 45% ink height relative to each density's bar height.
    private struct ToolbarIconTable {
        let toolbar: CGFloat
        let chip: CGFloat
        let annotate: CGFloat
        let star: CGFloat

        static func forDensity(_ tokens: DensityTokens) -> (DensityPreset, ToolbarIconTable) {
            let preset = DensityPreset(rawValue: tokens.id)
                ?? tokens.basedOn.flatMap(DensityPreset.init(rawValue:))
                ?? fallbackPreset(level: tokens.level)
            let table: ToolbarIconTable = switch preset {
            case .ultraCompact: ToolbarIconTable(toolbar: 18.5, chip: 15.0, annotate: 15.0, star: 21.0)
            case .compact:      ToolbarIconTable(toolbar: 21.0, chip: 17.0, annotate: 17.5, star: 23.5)
            case .cozy:         ToolbarIconTable(toolbar: 22.5, chip: 18.5, annotate: 18.5, star: 25.0)
            case .comfortable:  ToolbarIconTable(toolbar: 24.0, chip: 20.0, annotate: 19.5, star: 27.0)
            case .spacious:     ToolbarIconTable(toolbar: 26.5, chip: 22.0, annotate: 22.0, star: 29.5)
            }
            return (preset, table)
        }

        private static func fallbackPreset(level: Double) -> DensityPreset {
            if level < -0.15 { return .ultraCompact }
            if level < 0.25 { return .compact }
            if level < 0.75 { return .cozy }
            if level < 1.25 { return .comfortable }
            return .spacious
        }
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
