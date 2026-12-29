import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`: the row washed in its color,
/// stronger at the top, lit along the top edge and ringed in a hairline of the color (`GroupColor.paintGlass`'s stops).
/// Theme-scoped: drawn inside `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat, in ctx: CGContext) {
        guard let token = item.tint, frame.width > 0, frame.height > 0 else { return }
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        let a = GroupColor.glassAlpha * GroupColor.glassStep(selected: selected, softSelected: multi, hovered: hovered) * alpha
        let paint = glassGradientCache.tabGlass(for: token, tokens: themeTokens, alpha: a)
        if let gradient = paint.gradient {
            let clamped = max(0, min(metrics.cornerRadius, min(frame.width, frame.height) / 2))
            ctx.saveGState()
            if clamped > 0 {
                ctx.addPath(CGPath(roundedRect: frame, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
                ctx.clip()
            } else {
                ctx.clip(to: frame)
            }
            gradient.draw(in: frame, angle: isFlipped ? 90 : -90)
            ctx.restoreGState()
        }
        let hairline = Metrics.dividerThickness
        let ringRect = frame.insetBy(dx: hairline / 2, dy: hairline / 2)
        strokeRoundedRect(ringRect, radius: max(0, metrics.cornerRadius - hairline / 2), lineWidth: hairline, color: paint.stroke, in: ctx)
    }
}
