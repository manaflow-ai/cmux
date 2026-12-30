import AppKit
import CmuxNextDesign

/// `Divider`: a one-pixel hairline in the separator color across the width.
final class AppSceneDividerNSView: AppSceneNodeNSView {
    private static let lineActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    let lineLayer = CALayer()
    private(set) var appliedSeparatorColor: CGColor?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        lineLayer.actions = Self.lineActions
        layer?.addSublayer(lineLayer)
    }

    override func contentHeight(width: CGFloat) -> CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    override func layoutContent(in rect: CGRect) {
        if lineLayer.frame != rect { lineLayer.frame = rect }
    }

    override func paint() {
        performWithTheme {
            let color = Palette.separator.cgColor
            if appliedSeparatorColor == color, lineLayer.backgroundColor == color { return }
            lineLayer.backgroundColor = color
            appliedSeparatorColor = color
        }
    }
}
