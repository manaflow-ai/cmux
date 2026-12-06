import AppKit
import CmuxNextDesign

/// A colored tab's glass tint in the vertical tab list, the list's form of `TabCell+Glass`: the same wash
/// (`GlassTint.draw`, the one painter's stops and states), filled into the row's path. Theme-scoped: drawn inside
/// `draw(_:)`'s `performWithTheme`.
extension VerticalTabListView {
    /// The row's tint, over its own fill and under its icon and title.
    func drawGlass(_ item: TabItem, in frame: CGRect, selected: Bool, hovered: Bool, alpha: CGFloat) {
        guard let token = item.tint else { return }
        let multi = model.multiSelection.isMultiple && model.multiSelection.contains(item.id)
        GlassTint.draw(color: token.glassColor, alpha: GlassTint.alpha(selected: selected, softSelected: multi, hovered: hovered, dim: alpha),
                       in: frame, radius: metrics.cornerRadius, flipped: isFlipped)
    }
}
