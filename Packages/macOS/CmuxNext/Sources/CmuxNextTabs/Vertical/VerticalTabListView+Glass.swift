import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`: the row washed in its color,
/// stronger at the top, lit along the top edge and ringed in a hairline of the color (`GroupColor.paintGlass`'s stops).
/// Theme-scoped: drawn inside `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat,
                   ctx: CGContext, tokens: ThemeTokens, dividerThickness: CGFloat) {
        guard let token = item.tint else { return }
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        let a = GroupColor.glassAlpha * GroupColor.glassStep(selected: selected, softSelected: multi, hovered: hovered) * alpha
        guard let paint = drawCache.glassPaint(token: token, tokens: tokens, alpha: a) else { return }
        ctx.saveGState()
        ctx.addPath(VerticalTabDrawCache.roundedRectPath(frame, radius: metrics.cornerRadius))
        ctx.clip()
        let startY = isFlipped ? frame.minY : frame.maxY
        let endY = isFlipped ? frame.maxY : frame.minY
        ctx.drawLinearGradient(paint.gradient, start: CGPoint(x: frame.midX, y: startY),
                               end: CGPoint(x: frame.midX, y: endY), options: [])
        ctx.restoreGState()
        let inset = dividerThickness / 2
        VerticalTabDrawCache.strokeRoundedRect(ctx, frame.insetBy(dx: inset, dy: inset),
                                               radius: max(0, metrics.cornerRadius - inset),
                                               lineWidth: dividerThickness, color: paint.stroke)
    }
}
