import AppKit
import CmuxNextDesign
import QuartzCore

/// A colored tab's glass tint (Lawrence 2026-12-05 picked it from the color styles in #75022, "let's go with glass
/// tint and ship it"): the tab's pill washed in its color, stronger at the top and lit along the top edge, the same
/// glass a colored workspace row draws (`GroupColor.paintGlass`). One layer, made only for a tab with a color.
extension TabCell {
    /// Lays the tint over the pill (`layoutParts`); a tab with no color drops it.
    func layoutGlass(pill: CGRect) {
        guard item.tint != nil else {
            removeGlass()
            return
        }
        let glass = glassLayer ?? makeGlass()
        (glass.cornerRadius, glass.maskedCorners, glass.cornerCurve) =
            (backgroundLayer.cornerRadius, backgroundLayer.maskedCorners, backgroundLayer.cornerCurve)
        glass.frame = pill
        glass.isHidden = runsIntoCard
    }

    /// Colors the tint for the tab's state (theme-scoped, from `applyColors`): it steps up on hover and when selected,
    /// as a colored row's does.
    func applyGlass() {
        guard let tint = item.tint, let glass = glassLayer else { return }
        // A selected tab that runs into the content card (flush-goo) reads as part of the card: no tint and no hairline
        // across the join, as its own fill gives way to the card's.
        glass.isHidden = runsIntoCard
        let step = GroupColor.glassStep(selected: fillsSelection, softSelected: isMultiSelected, hovered: isHovered)
        // The cell's tree is flipped (its geometry runs top-down): a gradient's unit y of 1 is its visual top.
        GroupColor.paintGlass(glass, color: tint.glassRGB(tokens: themeScope.tokens).nsColor, alpha: GroupColor.glassAlpha * step, top: 1)
    }

    private func makeGlass() -> CAGradientLayer {
        let glass = CAGradientLayer()
        glass.actions = Self.noActions.merging(["colors": NSNull(), "locations": NSNull(), "borderColor": NSNull(),
                                                "borderWidth": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(),
                                                "cornerRadius": NSNull(), "maskedCorners": NSNull(), "hidden": NSNull()]) { own, _ in own }
        layer.insertSublayer(glass, above: backgroundLayer) // over the pill's own fill, under the icon and title
        glassLayer = glass
        // A new tint takes its colors now, inside the cell's theme.
        themeScope.perform { applyGlass() }
        return glass
    }

    private func removeGlass() {
        glassLayer?.removeFromSuperlayer()
        glassLayer = nil
    }
}
