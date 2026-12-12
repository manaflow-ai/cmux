public import AppKit
public import CmuxTheme

/// The glass tint of a group color (`workspaceColors.indicatorStyle` `glass`, the default; Lawrence 2026-12-05 picked
/// it from the color styles in #75022, "let's go with glass tint and ship it"). A workspace row and a tab with a color
/// draw a thin wash of it, stronger at the top and lit along the top edge, as light catches a pane of tinted glass.
extension GroupColor {
    /// The swatch with its chroma raised a quarter (OKLCH, same lightness and hue, at most 0.32): a thin wash of it
    /// over a translucent sidebar or tab bar still reads as the color, not as gray.
    nonisolated public func glassRGB(tokens: ThemeTokens) -> ThemeRGB {
        let lch = swatchRGB(tokens).withAlpha(1).oklch
        return ThemeRGB(oklchLightness: lch.lightness, chroma: min(0.32, lch.chroma * 1.25), hue: lch.hue)
    }

    /// ``glassRGB(tokens:)`` in the active theme scope (the app theme outside one).
    public var glassColor: NSColor {
        glassRGB(tokens: ThemeContext.active ?? ThemeScope.app.tokens).nsColor
    }

    /// The glass wash's opacity on a row or tab at rest; hover, a soft selection and a selection step it up
    /// (``glassStep(selected:softSelected:hovered:)``).
    nonisolated public static let glassAlpha: CGFloat = 0.16

    /// How much stronger the wash is in a state than at rest, so a tinted row or tab still reads as selected.
    nonisolated public static func glassStep(selected: Bool, softSelected: Bool = false, hovered: Bool) -> CGFloat {
        selected ? 2 : softSelected ? 1.5 : hovered ? 1.3 : 1
    }

    /// Paints `layer` as the glass wash of `color` at `alpha`, top to bottom: the lit top edge, the tint stronger at the
    /// top and fading toward the bottom, and a hairline of the color around it. `top` is the layer's unit y of its
    /// visual top (1 in a flipped tree such as a tab cell, else `layer.contentsAreFlipped() ? 0 : 1`).
    public static func paintGlass(_ layer: CAGradientLayer, color: NSColor, alpha: CGFloat, top: CGFloat) {
        let c = color.usingColorSpace(.sRGB) ?? color
        func tint(_ a: CGFloat) -> CGColor { c.withAlphaComponent(min(1, a)).cgColor }
        let lit = c.blended(withFraction: 0.45, of: .white) ?? c
        (layer.startPoint, layer.endPoint) = (CGPoint(x: 0.5, y: top), CGPoint(x: 0.5, y: 1 - top))
        layer.colors = [lit.withAlphaComponent(min(1, alpha * 1.9)).cgColor, tint(alpha * 1.35), tint(alpha * 0.75)]
        layer.locations = [0, 0.08, 1]
        layer.borderWidth = Metrics.dividerThickness
        layer.borderColor = tint(alpha * 1.6)
    }
}
