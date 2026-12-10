public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

extension Palette {
    /// The user's background for `kind` (`appearance.surfaces`, R55) in the
    /// active theme scope, or nil when the surface has no override and its
    /// owner keeps showing the window's one backdrop (R48). The owner paints
    /// it over the backdrop, in the hook that runs again on a theme change;
    /// `ThemeScope.setSurfaceBackgrounds` repaints every scope.
    public static func surfaceOverride(_ kind: SurfaceKind) -> NSColor? {
        if kind == .splitDivider { return splitDividerOverride }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let scope = ThemeContext.activeScope ?? ThemeScope.app
        return scope.surfaceBackgrounds.fill(for: kind, tokens: tokens, windowTint: WindowBackdrop.currentTint(tokens))?.nsColor
    }

    /// `kind`'s override for an owner that paints it straight over the window's one tint, whose color is `sheet`
    /// (``SurfaceBackgrounds/fill(for:tokens:windowTint:overSheet:)``); nil `sheet` is ``surfaceOverride(_:)``.
    public static func surfaceOverride(_ kind: SurfaceKind, overSheet sheet: ThemeRGB?) -> NSColor? {
        if kind == .splitDivider { return splitDividerOverride }
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let scope = ThemeContext.activeScope ?? ThemeScope.app
        return scope.surfaceBackgrounds.fill(for: kind, tokens: tokens, windowTint: WindowBackdrop.currentTint(tokens),
                                             overSheet: sheet)?.nsColor
    }

    /// The split divider's line in the active scope (``SurfaceBackgrounds/dividerLine(base:)``) over
    /// ``chromeDivider``, or nil when it has no override. Under `appearance.borders` none it draws nothing, as pages
    /// do (`WebTheme.chromeDivider`): the clear divider made opaque would be a black line.
    private static var splitDividerOverride: NSColor? {
        guard Borders.drawsLines else { return nil }
        let scope = ThemeContext.activeScope ?? ThemeScope.app
        let divider = chromeDivider.usingColorSpace(.sRGB) ?? chromeDivider
        let base = ThemeRGB(red: Double(divider.redComponent), green: Double(divider.greenComponent),
                            blue: Double(divider.blueComponent), alpha: Double(divider.alphaComponent))
        return scope.surfaceBackgrounds.dividerLine(base: base)?.nsColor
    }

    /// `kind`'s background: its override, else `fallback` (what the owner
    /// painted before overrides existed).
    public static func fill(for kind: SurfaceKind, default fallback: @autoclosure () -> NSColor) -> NSColor {
        surfaceOverride(kind) ?? fallback()
    }

    /// `kind`'s override laid over `base` as one opaque color, for owners
    /// that must stay opaque (a docked column hides what scrolls under it);
    /// `base` without an override.
    public static func opaqueFill(for kind: SurfaceKind, base: NSColor) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        guard let rgb = base.usingColorSpace(.sRGB) else { return base }
        let baseRGB = ThemeRGB(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent))
        let scope = ThemeContext.activeScope ?? ThemeScope.app
        return scope.surfaceBackgrounds.opaqueFill(for: kind, tokens: tokens, base: baseRGB,
                                                   windowTint: WindowBackdrop.currentTint(tokens)).nsColor
    }

    /// Half-muted toolbar and omnibar ink on the New Tab page (66% toward primary text on dark, 62% on light)
    /// for clear separation above the muted Back, Forward and Reload buttons.
    public static var newTabMutedInk: NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let ground = tokens.windowBackground.withAlpha(1)
        let primary = tokens.textPrimary.withAlpha(1)
        return ground.mixed(toward: primary, tokens.isDark ? 0.66 : 0.62).nsColor
    }

    /// Subtle neutral disc plate for the default profile badge on the New Tab page, preserving the window ground's OKLCH hue.
    public static var newTabProfilePlate: NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let opaque = tokens.windowBackground.withAlpha(1)
        let lch = opaque.oklch
        let deltaL = tokens.isDark ? 0.024 : -0.028
        let baseL = deltaL >= 0 ? max(lch.lightness, 0.145) : lch.lightness
        let nextL = min(max(baseL + deltaL, 0.02), 0.995)
        let target = ThemeRGB(oklchLightness: nextL, chroma: lch.chroma, hue: lch.hue)
        var alpha = tokens.isDark ? 0.032 : 0.036
        for (b, t) in [(opaque.red, target.red), (opaque.green, target.green), (opaque.blue, target.blue)] {
            if t > b, b < 1 { alpha = max(alpha, (t - b) / (1 - b)) }
            else if t < b, b > 0 { alpha = max(alpha, (b - t) / b) }
        }
        alpha = min(max(alpha, 0.01), 0.35)
        func channel(_ b: Double, _ t: Double) -> Double { min(max(b + (t - b) / alpha, 0), 1) }
        return ThemeRGB(red: channel(opaque.red, target.red), green: channel(opaque.green, target.green),
                        blue: channel(opaque.blue, target.blue), alpha: alpha).nsColor
    }
    /// Active tab pill fill in Shell: translucent theme ink on dark themes (shared 1:1 with the browser omnibar
    /// pill so tabs and omnibar have the same color and transparency) and lifted card surface on light themes.
    public static func shellActiveTabFill(highlighted: Bool = true) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let frosted = !WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
            && !ReduceTransparency.shared.isEnabled
        if tokens.isDark {
            let alpha: CGFloat = highlighted ? (frosted ? 0.11 : 0.085) : (frosted ? 0.065 : 0.05)
            return tokens.textPrimary.withAlpha(1).nsColor.withAlphaComponent(alpha).onByteAlpha
        }
        return tokens.surfaceBackground.withAlpha(highlighted ? 0.94 : 0.72).nsColor
    }
}
