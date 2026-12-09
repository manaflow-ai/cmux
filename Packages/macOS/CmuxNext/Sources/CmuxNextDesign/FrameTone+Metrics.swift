public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// Subtle Tone's frame in the theme's ink (``FrameTone``): what the shade around the card, the flush corner's
/// wedges, a lower strip's toned row and every tab state on the frame draw.
extension Metrics {
    /// The theme-derived frame share for `tokens` (``FrameTone/share(_:)``): at most 26 OKLCH conversions, no cache.
    static func frameShare(_ tokens: ThemeTokens) -> Double { FrameTone.share(tokens) }

    /// The tokens a theme-free caller paints with: the active scope's, else the app's.
    static var activeTokens: ThemeTokens { ThemeContext.active ?? ThemeScope.app.tokens }

    /// Whether the frame around the card uses the lifted ink shell: active for the rounded
    /// four-sided shell (Shell or Connected Tab Sheet) or Subtle Tone on Flat.
    public static var drawsInkFrame: Bool {
        mainPaneCurved && CornerFlush.current.isOn
            && (DesignSettings.shared.chromeStyle.drawsShell || DesignSettings.shared.effectiveTitleAreaTone == .subtleTone)
    }

    /// Outer shell alpha (theme ink over the card surface, or a subtle veil over the frosted wallpaper):
    /// driven by ``TabLayoutStyle/shellShade(isDark:frosted:)`` in Shell / Connected Tab Sheet, or Subtle
    /// Tone's theme-derived frame share in Flat, scaled by `appearance.titleAreaContrast`.
    public static func inkFrameShade(isDark: Bool, tokens: ThemeTokens? = nil, frosted: Bool? = nil) -> CGFloat? {
        guard drawsInkFrame else { return nil }
        let theme = tokens ?? activeTokens
        if DesignSettings.shared.chromeStyle.drawsShell {
            let isFrosted = frosted ?? (!WindowBackdrop.current(theme, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
                && !ReduceTransparency.shared.isEnabled)
            let share = TabLayoutStyle.current.shellShade(isDark: isDark, frosted: isFrosted)
            return min(1, max(0, share * DesignSettings.shared.titleAreaContrast))
        }
        let share = theme.isDark == isDark ? frameShare(theme) : FrameTone.frameRung
        return min(1, max(0, CGFloat(share) * DesignSettings.shared.titleAreaContrast))
    }

    /// Outer frame shade for callers that already know whether the window backdrop is frosted
    /// (avoiding an extra backdrop lookup per redraw).
    public static func mainPaneChromeShade(isDark: Bool, tokens: ThemeTokens? = nil, frosted: Bool) -> CGFloat {
        if let frame = inkFrameShade(isDark: isDark, tokens: tokens, frosted: frosted) { return frame }
        return mainPaneChromeShade(isDark: isDark, tokens: tokens)
    }

    /// The color the chrome's frame is washed in, opaque (its alpha is ``mainPaneChromeShade(isDark:)``):
    /// on dark themes in Shell / Connected Tab Sheet, black recesses the outer shell; otherwise the theme's ink.
    public static func chromeFrameInk(_ tokens: ThemeTokens? = nil, frosted: Bool? = nil) -> NSColor {
        guard drawsInkFrame else { return .black }
        let theme = tokens ?? activeTokens
        if DesignSettings.shared.chromeStyle.drawsShell && theme.isDark { return .black }
        return theme.textPrimary.withAlpha(1).nsColor
    }

    /// A tab's state on Subtle Tone's frame, one theme step over its ground (the frame, at
    /// ``inkFrameShade(isDark:tokens:)``): hover and multi-selection one step, a press two (``FrameTone``). Each
    /// step is the theme's own frame share, so a state reads as far from the frame as the frame does from the card,
    /// on every theme and over glass alike. nil off the ink frame or under the least shade a folder tab reads at,
    /// where the tokens' own fills apply.
    public struct FrameStateFills: Sendable {
        public let hover: NSColor
        public let pressed: NSColor
    }

    public static func frameStateFills(_ tokens: ThemeTokens? = nil) -> FrameStateFills? {
        let theme = tokens ?? activeTokens
        // On dark themes in Shell / Connected Tab Sheet, the shell recesses with black rather than lifting with white ink.
        if DesignSettings.shared.chromeStyle.drawsShell && theme.isDark { return nil }
        let isFrosted = !WindowBackdrop.current(theme, reduceTransparency: ReduceTransparency.shared.isEnabled).panesPaintBackground
            && !ReduceTransparency.shared.isEnabled
        guard let under = inkFrameShade(isDark: theme.isDark, tokens: theme, frosted: isFrosted), under >= folderTabMinimumShade else { return nil }
        let step = frameShare(theme), ground = Double(under)
        let ink = theme.textPrimary.withAlpha(1)
        func fill(_ steps: Double) -> NSColor {
            ink.withAlpha(FrameTone.wash(rung: ground + step * steps, over: ground)).nsColor
        }
        return FrameStateFills(hover: fill(1), pressed: fill(2))
    }

    /// A dragged tab on Subtle Tone's frame: the card's own surface, lifted (solid in an opaque window, the floating
    /// glass over a see-through one, ``WindowBackdrop/dragLiftFill(_:)``), so the tab picked up is the same material
    /// as the folder it left. nil off the ink frame.
    public static func frameLiftSurface(_ tokens: ThemeTokens? = nil) -> NSColor? {
        guard drawsInkFrame else { return nil }
        return (tokens ?? activeTokens).surfaceBackground.withAlpha(1).nsColor
    }
}
