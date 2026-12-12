public import AppKit
public import CmuxTheme

/// The glass tint of a colored workspace row, tab or screen (`workspaceColors.indicatorStyle` `glass`, the default;
/// Lawrence 2026-12-05 picked it from the color styles in #75022, "let's go with glass tint and ship it", then "we need
/// same glass tint for individual tabs + screens, same code as workspaces tint"). Every surface that draws one calls
/// this type: a layer-backed row or tab paints a `CAGradientLayer` (``paint(_:color:alpha:top:)``), a list drawn in
/// `draw(_:)` fills a path (``draw(color:alpha:in:radius:flipped:)``), and both take their stops, strength and states
/// from here. tests/test_glass_tint_one_source.py refuses a source that builds the wash itself.
public struct GlassTint {
    public init() {}
    /// The wash's opacity at rest; hover, a soft selection and a selection step it up (``alpha(selected:softSelected:hovered:dim:)``).
    nonisolated public static let restAlpha: CGFloat = 0.16

    /// The wash's opacity for a state: a selected row or tab twice the rest, a soft selection (a multi-selected or
    /// on-screen one) 1.5 times, a hovered one 1.3 times, times `dim` (an archived row's).
    nonisolated public static func alpha(selected: Bool, softSelected: Bool = false, hovered: Bool, dim: CGFloat = 1) -> CGFloat {
        restAlpha * (selected ? 2 : softSelected ? 1.5 : hovered ? 1.3 : 1) * dim
    }

    /// The wash of `color` at `alpha`, top to bottom: the lit top edge, the tint stronger at the top and fading toward
    /// the bottom, and a hairline of the color around it.
    public struct Stops {
        public let colors: [NSColor]
        public let locations: [CGFloat]
        public let hairline: NSColor
    }

    public static func stops(color: NSColor, alpha: CGFloat) -> Stops {
        let c = color.usingColorSpace(.sRGB) ?? color
        let lit = c.blended(withFraction: 0.45, of: .white) ?? c
        return Stops(colors: [lit.withAlphaComponent(min(1, alpha * 1.9)), c.withAlphaComponent(min(1, alpha * 1.35)),
                              c.withAlphaComponent(min(1, alpha * 0.75))],
                     locations: [0, 0.08, 1], hairline: c.withAlphaComponent(min(1, alpha * 1.6)))
    }

    /// The wash of `color` at `alpha` over `ground` across its middle (its stops run 1.35x at the top to 0.75x at the
    /// bottom), where a badge's cutout ring sits: the ring blends into the tint instead of drawing a gray halo.
    public static func middle(over ground: NSColor, color: NSColor, alpha: CGFloat) -> NSColor {
        let c = color.usingColorSpace(.sRGB) ?? color
        return ground.usingColorSpace(.sRGB)?.blended(withFraction: min(1, alpha * 1.05), of: c) ?? ground
    }

    /// A wash layer with no implicit animations: it follows its row or tab at once.
    public static func makeLayer() -> CAGradientLayer {
        let wash = CAGradientLayer()
        wash.actions = ["colors": NSNull(), "locations": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull(),
                        "bounds": NSNull(), "position": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(),
                        "cornerRadius": NSNull(), "maskedCorners": NSNull(), "hidden": NSNull()]
        wash.cornerCurve = Metrics.tabCornerCurve
        return wash
    }

    /// Paints `layer` as the wash. `top` is the layer's unit y of its visual top (1 in a flipped tree such as a tab
    /// cell, else `layer.contentsAreFlipped() ? 0 : 1`).
    public static func paint(_ layer: CAGradientLayer, color: NSColor, alpha: CGFloat, top: CGFloat) {
        let stops = stops(color: color, alpha: alpha)
        (layer.startPoint, layer.endPoint) = (CGPoint(x: 0.5, y: top), CGPoint(x: 0.5, y: 1 - top))
        layer.colors = stops.colors.map(\.cgColor)
        layer.locations = stops.locations.map { NSNumber(value: Double($0)) }
        layer.borderWidth = Metrics.dividerThickness
        layer.borderColor = stops.hairline.cgColor
    }

    /// Fills `rect` (rounded by `radius`) with the wash in the current graphics context, for a view drawn in
    /// `draw(_:)`; `flipped` is the view's `isFlipped`.
    public static func draw(color: NSColor, alpha: CGFloat, in rect: CGRect, radius: CGFloat, flipped: Bool) {
        let stops = stops(color: color, alpha: alpha)
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGradient(colors: stops.colors, atLocations: stops.locations, colorSpace: .sRGB)?
            .draw(in: shape, angle: flipped ? 90 : -90)
        let hairline = Metrics.dividerThickness
        let inner = max(0, radius - hairline / 2)
        let ring = NSBezierPath(roundedRect: rect.insetBy(dx: hairline / 2, dy: hairline / 2), xRadius: inner, yRadius: inner)
        ring.lineWidth = hairline
        stops.hairline.setStroke()
        ring.stroke()
    }
}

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
}
