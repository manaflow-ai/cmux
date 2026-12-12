import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`: the row washed in its color,
/// stronger at the top, lit along the top edge and ringed in a hairline of the color (`GroupColor.paintGlass`'s stops).
/// Theme-scoped: drawn inside `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat) {
        guard let token = item.tint else { return }
        let color = token.glassColor.usingColorSpace(.sRGB) ?? token.glassColor
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        let a = GroupColor.glassAlpha * GroupColor.glassStep(selected: selected, softSelected: multi, hovered: hovered) * alpha
        let lit = color.blended(withFraction: 0.45, of: .white) ?? color
        let shape = NSBezierPath(roundedRect: frame, xRadius: metrics.cornerRadius, yRadius: metrics.cornerRadius)
        NSGradient(colors: [lit.withAlphaComponent(min(1, a * 1.9)), color.withAlphaComponent(min(1, a * 1.35)),
                            color.withAlphaComponent(a * 0.75)],
                   atLocations: [0, 0.08, 1], colorSpace: .sRGB)?.draw(in: shape, angle: isFlipped ? 90 : -90)
        let hairline = Metrics.dividerThickness
        let ring = NSBezierPath(roundedRect: frame.insetBy(dx: hairline / 2, dy: hairline / 2),
                                xRadius: max(0, metrics.cornerRadius - hairline / 2), yRadius: max(0, metrics.cornerRadius - hairline / 2))
        ring.lineWidth = hairline
        color.withAlphaComponent(min(1, a * 1.6)).setStroke()
        ring.stroke()
    }
}
