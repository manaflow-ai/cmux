import AppKit
import CmuxNextDesign
import QuartzCore

nonisolated private final class AccentGlowLayer: CALayer {
    nonisolated struct ShapeKey: Equatable {
        let size: CGSize
        let corner: CGFloat
        let spill: CGFloat
    }

    @MainActor var appliedShapeKey: ShapeKey?

    override init() { super.init() }
    override init(layer: Any) { super.init(layer: layer) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// The theme's accent glow (`appearance.accentGlow.*`, `ThemeFlourishes.Glow`): a soft light of
/// the theme's color around the focused pane's content area, outside it only (a mask keeps it off
/// the content). It shows on the focused pane (by keyboard or click), `focusRing.enabled` or not.
/// No glow set: no layer exists and the overlay is today's.
extension PaneOverlayView {
    /// The glow's layer, made the first time a glow is set (below the overlay's other layers).
    private func accentGlowLayerIfNeeded() -> CALayer? {
        if let accentGlowLayer { return accentGlowLayer }
        guard accentGlow != nil, let root = layer else { return nil }
        let glowLayer = AccentGlowLayer()
        glowLayer.opacity = 0
        glowLayer.shadowOffset = .zero
        glowLayer.isHidden = !showsContentFrame
        root.insertSublayer(glowLayer, at: 0)
        accentGlowLayer = glowLayer
        return glowLayer
    }

    /// Frames the glow on the ring's rect (`layoutLayers`, inside its action-free transaction).
    func layoutAccentGlow(rect: CGRect, radius: CGFloat) {
        guard let glow = accentGlow, let glowLayer = accentGlowLayerIfNeeded() else { return }
        if glowLayer.frame != rect { glowLayer.frame = rect }
        if glowLayer.shadowRadius != glow.radius { glowLayer.shadowRadius = glow.radius }
        let shadowOpacity = Float(glow.opacity)
        if glowLayer.shadowOpacity != shadowOpacity { glowLayer.shadowOpacity = shadowOpacity }
        let size = rect.size
        let corner = max(0, min(radius, min(size.width, size.height) / 2))
        let spill = glow.radius * 3 + 1
        let shapeKey = AccentGlowLayer.ShapeKey(size: size, corner: corner, spill: spill)
        if let typed = glowLayer as? AccentGlowLayer, typed.appliedShapeKey == shapeKey,
           glowLayer.shadowPath != nil, glowLayer.mask is CAShapeLayer { return }
        let shape = CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: corner, cornerHeight: corner, transform: nil)
        // Given, so Core Animation needs no offscreen pass to find the shadow.
        glowLayer.shadowPath = shape
        // Outside only: the mask covers the glow's reach, less the content area.
        let reach = CGRect(origin: .zero, size: size).insetBy(dx: -spill, dy: -spill)
        let path = CGMutablePath()
        path.addRect(CGRect(origin: .zero, size: reach.size))
        path.addPath(shape, transform: CGAffineTransform(translationX: spill, y: spill))
        let mask = (glowLayer.mask as? CAShapeLayer) ?? CAShapeLayer()
        if mask.fillRule != .evenOdd { mask.fillRule = .evenOdd }
        if mask.frame != reach { mask.frame = reach }
        mask.path = path
        if glowLayer.mask !== mask { glowLayer.mask = mask }
        (glowLayer as? AccentGlowLayer)?.appliedShapeKey = shapeKey
    }

    /// Shows the glow on the focused pane; as the ring, one leaving goes at once and one
    /// arriving eases in.
    func applyAccentGlowOpacity(shows: Bool, animated: Bool) {
        guard let glowLayer = accentGlowLayerIfNeeded() else { return }
        let value: Float = shows ? 1 : 0
        guard value != glowLayer.opacity else { return }
        if value < glowLayer.opacity {
            Motion.panes.transaction(nil) {
                if glowLayer.animation(forKey: "opacity") != nil { glowLayer.removeAnimation(forKey: "opacity") }
                glowLayer.opacity = value
            }
        } else {
            Motion.feedback.transaction(animated ? .focus : nil) { glowLayer.opacity = value }
        }
    }

    /// The glow's color for this view's appearance (`applyColors`, inside `performWithTheme`).
    func applyAccentGlowColor() {
        guard let glow = accentGlow, let accentGlowLayer else { return }
        let color = glow.color(dark: themeTokens.isDark).nsColor.cgColor
        if accentGlowLayer.shadowColor != color { accentGlowLayer.shadowColor = color }
    }
}
