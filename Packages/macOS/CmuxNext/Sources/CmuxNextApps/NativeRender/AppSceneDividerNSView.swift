import AppKit
import CmuxNextDesign

/// `Divider`: a one-pixel hairline in the separator color across the width.
final class AppSceneDividerNSView: AppSceneNodeNSView {
    private(set) var appliedSeparatorColor: CGColor?

    override func contentHeight(width: CGFloat) -> CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    override func paint() {
        performWithTheme {
            guard let hostLayer = layer else { return }
            let color = Palette.separator.cgColor
            if appliedSeparatorColor == color, hostLayer.backgroundColor == color { return }
            hostLayer.backgroundColor = color
            appliedSeparatorColor = color
        }
    }
}
