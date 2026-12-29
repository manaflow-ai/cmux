import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`: the row washed in its color,
/// stronger at the top, lit along the top edge and ringed in a hairline of the color (`GroupColor.paintGlass`'s stops).
/// Theme-scoped: drawn inside `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat) {
        guard let token = item.tint else { return }
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        let a = GroupColor.glassAlpha * GroupColor.glassStep(selected: selected, softSelected: multi, hovered: hovered) * alpha
        let paint = glassGradientCache.tabGlass(for: token, tokens: themeTokens, alpha: a)
        let shape = NSBezierPath(roundedRect: frame, xRadius: metrics.cornerRadius, yRadius: metrics.cornerRadius)
        paint.gradient?.draw(in: shape, angle: isFlipped ? 90 : -90)
        let hairline = Metrics.dividerThickness
        let ring = NSBezierPath(roundedRect: frame.insetBy(dx: hairline / 2, dy: hairline / 2),
                                xRadius: max(0, metrics.cornerRadius - hairline / 2), yRadius: max(0, metrics.cornerRadius - hairline / 2))
        ring.lineWidth = hairline
        paint.stroke.setStroke()
        ring.stroke()
    }
}
