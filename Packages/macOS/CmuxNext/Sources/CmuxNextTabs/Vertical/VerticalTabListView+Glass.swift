import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat, pass: VerticalTabDraw) {
        guard let token = item.tint, frame.width > 0, frame.height > 0 else { return }
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        let a = GroupColor.glassAlpha * GroupColor.glassStep(selected: selected, softSelected: multi, hovered: hovered) * alpha
        let paint = glassGradientCache.tabGlass(for: token, tokens: themeTokens, alpha: a)
        if let gradient = paint.gradient {
            pass.drawClippedGradient(gradient, in: frame, radius: metrics.cornerRadius, angle: isFlipped ? 90 : -90)
        }
        let hairline = Metrics.dividerThickness
        pass.strokeRoundedRect(frame.insetBy(dx: hairline / 2, dy: hairline / 2),
                               radius: max(0, metrics.cornerRadius - hairline / 2),
                               lineWidth: hairline, color: paint.stroke)
    }
}
