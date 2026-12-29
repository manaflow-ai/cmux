public import AppKit
public import CmuxTheme
import CmuxNextDesignTokens

/// One foreground for every glyph on a surface (cx-qno.22, Lawrence
/// 2026-10-11: the group header's more dots read paler than its chevron).
/// A header's name, chevron, more and add buttons, pin and icon all take this
/// one color, derived from the surface under them, so no glyph is paler than
/// another and each one keeps WCAG text contrast (4.5:1, which also covers
/// the 3:1 icons need) on the surface and on the hover and pressed fills its
/// buttons add. Hover and press show as the button's fill, never as a
/// different glyph color. The ground is opaque: over a see-through window
/// the wallpaper is not known here, the same limit every text token has.
/// A glyph with its own chosen color (an icon tint, an emoji) is the
/// person's content and keeps that color.
extension ThemeTokens {
    /// The ink for glyphs on `fill` (nil: no fill) painted over `base`.
    ///
    /// The theme's primary text color when it reaches 4.5:1 on every state
    /// surface; else near-black or white, whichever reads on a colored fill;
    /// else the best of them pushed to the minimum.
    ///
    /// - Parameters:
    ///   - fill: A fill under the glyphs (a translucent fill composites over `base`).
    ///   - base: The surface under the fill; nil is the sidebar background.
    /// - Returns: An opaque ink.
    nonisolated public func glyphInk(over fill: ThemeRGB? = nil, base: ThemeRGB? = nil) -> ThemeRGB {
        let ground = (base ?? sidebarBackground).withAlpha(1)
        let s0 = fill?.composited(over: ground) ?? ground
        let s1 = hoverFill.composited(over: s0)
        let s2 = pressedFill.composited(over: s0)
        let l0 = s0.relativeLuminance
        let l1 = s1.relativeLuminance
        let l2 = s2.relativeLuminance
        @inline(__always)
        func worst(_ inkLum: Double) -> Double {
            min(contrastRatio(inkLum, l0), min(contrastRatio(inkLum, l1), contrastRatio(inkLum, l2)))
        }
        let c0 = textPrimary.composited(over: s0)
        let c1 = ThemeRGB(hex: 0x1F1F1F)
        let c2 = ThemeRGB.white
        let c3 = ThemeRGB.black
        let w0 = worst(c0.relativeLuminance)
        if w0 >= Self.minimumTextContrast { return c0 }
        let w1 = worst(c1.relativeLuminance)
        if w1 >= Self.minimumTextContrast { return c1 }
        let w2 = worst(c2.relativeLuminance)
        if w2 >= Self.minimumTextContrast { return c2 }
        let w3 = worst(c3.relativeLuminance)
        if w3 >= Self.minimumTextContrast { return c3 }

        var best = c0
        var bestW = w0
        if bestW < w1 { best = c1; bestW = w1 }
        if bestW < w2 { best = c2; bestW = w2 }
        if bestW < w3 { best = c3 }

        let bestLum = best.relativeLuminance
        let d0 = contrastRatio(bestLum, l0)
        let d1 = contrastRatio(bestLum, l1)
        let d2 = contrastRatio(bestLum, l2)
        var hardest = s0
        var hardestD = d0
        if d1 < hardestD { hardest = s1; hardestD = d1 }
        if d2 < hardestD { hardest = s2 }
        return Self.readable(best, over: hardest, minimum: Self.minimumTextContrast)
    }
}

/// The inks a colored chip may take (`ThemeTokens.chip`).
public nonisolated enum ChipInks: Sendable {
    /// The theme's primary text when it reads, else near-black or white.
    case theme
    /// Near-black or white, whichever has more contrast on the chip's color.
    case onColor
}

extension ThemeTokens {
    /// A colored chip (the solid group header, cx-qno.22) and its one ink:
    /// the ink is chosen once on `color`, then the chip color is moved away
    /// from the ink until the ink holds 4.5:1 on the chip, on its hover and
    /// drop steps, and on its buttons' hover and pressed fills over those.
    /// The ink never changes with hover, so it cannot flip while a fill fades.
    ///
    /// - Parameters:
    ///   - color: The chip's color as chosen (opaque).
    ///   - inks: Which inks the chip may take.
    /// - Returns: The chip color to paint at rest and its ink.
    nonisolated public func chip(_ color: ThemeRGB, inks: ChipInks = .theme) -> (fill: ThemeRGB, ink: ThemeRGB) {
        let bar = color.withAlpha(1)
        let nearBlack = ThemeRGB(hex: 0x1F1F1F)
        let white = ThemeRGB.white

        // Precompute the 7 distinct state luminances of `bar` once for candidate selection.
        let barLum = bar.relativeLuminance
        let hovered0 = hoverFill.composited(over: bar)
        let dropped0 = pressedFill.composited(over: bar)
        let l0 = barLum
        let l1 = hovered0.relativeLuminance
        let l2 = dropped0.relativeLuminance
        let l3 = hoverFill.composited(over: hovered0).relativeLuminance
        let l4 = pressedFill.composited(over: hovered0).relativeLuminance
        let l5 = hoverFill.composited(over: dropped0).relativeLuminance
        let l6 = pressedFill.composited(over: dropped0).relativeLuminance

        @inline(__always)
        func worstOnBar(_ inkLum: Double) -> Double {
            var m = contrastRatio(inkLum, l0)
            m = min(m, contrastRatio(inkLum, l1))
            m = min(m, contrastRatio(inkLum, l2))
            m = min(m, contrastRatio(inkLum, l3))
            m = min(m, contrastRatio(inkLum, l4))
            m = min(m, contrastRatio(inkLum, l5))
            m = min(m, contrastRatio(inkLum, l6))
            return m
        }

        let nearBlackLum = nearBlack.relativeLuminance
        let whiteLum = white.relativeLuminance
        let ink: ThemeRGB
        let inkLum: Double
        switch inks {
        case .theme:
            let primary = textPrimary.composited(over: bar)
            let primaryLum = primary.relativeLuminance
            let w0 = worstOnBar(primaryLum)
            if w0 >= Self.minimumTextContrast {
                ink = primary; inkLum = primaryLum
            } else {
                let w1 = worstOnBar(nearBlackLum)
                if w1 >= Self.minimumTextContrast {
                    ink = nearBlack; inkLum = nearBlackLum
                } else {
                    let w2 = worstOnBar(whiteLum)
                    if w2 >= Self.minimumTextContrast {
                        ink = white; inkLum = whiteLum
                    } else if w0 < w1 {
                        if w1 < w2 { ink = white; inkLum = whiteLum } else { ink = nearBlack; inkLum = nearBlackLum }
                    } else {
                        if w0 < w2 { ink = white; inkLum = whiteLum } else { ink = primary; inkLum = primaryLum }
                    }
                }
            }
        case .onColor:
            let firstDark = contrastRatio(nearBlackLum, barLum) >= contrastRatio(whiteLum, barLum)
            let c0 = firstDark ? nearBlack : white
            let c0Lum = firstDark ? nearBlackLum : whiteLum
            let c1 = firstDark ? white : nearBlack
            let c1Lum = firstDark ? whiteLum : nearBlackLum
            let w0 = worstOnBar(c0Lum)
            if w0 >= Self.minimumTextContrast {
                ink = c0; inkLum = c0Lum
            } else {
                let w1 = worstOnBar(c1Lum)
                if w1 >= Self.minimumTextContrast || w0 < w1 {
                    ink = c1; inkLum = c1Lum
                } else {
                    ink = c0; inkLum = c0Lum
                }
            }
        }

        let minContrast = Self.minimumTextContrast
        @inline(__always)
        func allStatesRead(_ candidate: ThemeRGB) -> Bool {
            if contrastRatio(inkLum, candidate.relativeLuminance) < minContrast { return false }
            let hovered = hoverFill.composited(over: candidate)
            if contrastRatio(inkLum, hovered.relativeLuminance) < minContrast { return false }
            let dropped = pressedFill.composited(over: candidate)
            if contrastRatio(inkLum, dropped.relativeLuminance) < minContrast { return false }
            if contrastRatio(inkLum, hoverFill.composited(over: hovered).relativeLuminance) < minContrast { return false }
            if contrastRatio(inkLum, pressedFill.composited(over: hovered).relativeLuminance) < minContrast { return false }
            if contrastRatio(inkLum, hoverFill.composited(over: dropped).relativeLuminance) < minContrast { return false }
            if contrastRatio(inkLum, pressedFill.composited(over: dropped).relativeLuminance) < minContrast { return false }
            return true
        }

        let pole: ThemeRGB = inkLum > 0.5 ? .black : .white
        var fill = bar
        var step = 0.0
        // Fast check on initial `bar` using already-computed `worstOnBar(inkLum)`.
        if worstOnBar(inkLum) < minContrast {
            while step < 1 {
                step += 0.02
                fill = bar.mixed(toward: pole, step)
                if allStatesRead(fill) { break }
            }
        }
        return (fill, ink)
    }
}

extension Palette {

    /// ``CmuxTheme/ThemeTokens/glyphInk(over:base:)`` in the active theme
    /// scope for a sidebar glyph, for a fill named by its token (nil: no
    /// fill). The ground is the sidebar as it paints: the person's sidebar
    /// background (`appearance.surfaces.sidebar`) when set, else the theme's.
    @MainActor public static func glyphInk(over fill: KeyPath<ThemeTokens, ThemeRGB>? = nil) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let ground = ThemeScope.app.surfaceBackgrounds.opaqueFill(for: .sidebar, tokens: tokens,
                                                                  base: tokens.sidebarBackground.withAlpha(1))
        return tokens.glyphInk(over: fill.map { tokens[keyPath: $0] }, base: ground).nsColor
    }
}
