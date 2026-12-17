import AppKit
import CmuxNextDesign

extension TabStripView {
    var newTabControlsWidth: CGFloat {
        guard showsTypeChooser else { return metrics.newTabButtonWidth }
        // Circles: the ⌄ takes the +'s square, so both circles are one diameter. Split: classic's narrower segment.
        switch trailingButtons {
        case .circles: return metrics.newTabButtonWidth * 2
        case .split: return metrics.newTabButtonWidth + TabTrailingButtons.splitChevronWidth(plusWidth: metrics.newTabButtonWidth)
        case .plates, .glyphs, .merged: return metrics.newTabButtonWidth + Metrics.smallIconSize + Metrics.space2
        }
    }
}
