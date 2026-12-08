import AppKit
import CmuxNextDesign
import QuartzCore

extension DividerHandleView {
    /// Card-body guide line inside Shell / Connected Tab Sheet 5 pt moats, kept below the tab strip
    /// and clear of both rounded card corners.
    var shellIslandLineFrame: CGRect {
        let t = Metrics.lineWidth(1.5)
        let cardR = TabLayoutStyle.current.cardCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
        switch axis {
        case .horizontal:
            let stripH = Metrics.tabStripHeight
            let topInset = bounds.height > stripH + 2 * cardR + 12 ? stripH + cardR : min(cardR, bounds.height / 3)
            let bottomInset = min(cardR, max(0, bounds.height - topInset) / 2)
            return CGRect(x: (bounds.width - t) / 2, y: topInset, width: t, height: max(0, bounds.height - topInset - bottomInset))
        case .vertical:
            // Stacked splits and rows use 0 pt divider thickness so the 5 pt moat sits immediately below bounds.midY.
            let centerY = min(bounds.height - t / 2, bounds.midY + TabLayoutStyle.current.bezelInset / 2)
            let endInset = min(cardR, bounds.width / 3)
            return CGRect(x: endInset, y: centerY - t / 2, width: max(0, bounds.width - 2 * endInset), height: t)
        }
    }

    /// Centered tactile capsule pill inside the Shell / Connected Tab Sheet moat, sized to stay clear of adjacent card rims.
    func islandPillFrame(along guide: CGRect) -> CGRect {
        guard isShellIslandSplit, guide.width > 0 || guide.height > 0 else { return .zero }
        let t = Metrics.lineWidth(min(3, max(1.5, TabLayoutStyle.current.bezelInset - 1)))
        let maxLen = Metrics.scale(44)
        return switch axis {
        case .horizontal:
            CGRect(x: guide.midX - t / 2, y: guide.midY - min(maxLen, guide.height) / 2, width: t, height: min(maxLen, guide.height))
        case .vertical:
            CGRect(x: guide.midX - min(maxLen, guide.width) / 2, y: guide.midY - t / 2, width: min(maxLen, guide.width), height: t)
        }
    }

    func applyShellIslandColors() {
        glow.set(.rest)
        let active = isDragging || (isHovered && showsActiveLine)
        performWithTheme {
            let guideColor: NSColor
            let pillColor: NSColor
            if isDragging {
                guideColor = Palette.accent.withAlphaComponent(0.32)
                pillColor = Palette.accent.withAlphaComponent(0.92)
            } else if active {
                guideColor = Palette.textPrimary.withAlphaComponent(0.14)
                pillColor = Palette.textPrimary.withAlphaComponent(0.42)
            } else {
                guideColor = .clear
                pillColor = .clear
            }
            Motion.feedback.transaction(.hover) {
                line.backgroundColor = guideColor.cgColor
                line.cornerRadius = Metrics.capsuleRadius(line.bounds.size)
                islandPill.backgroundColor = pillColor.cgColor
                islandPill.cornerRadius = Metrics.capsuleRadius(islandPill.bounds.size)
            }
        }
    }
}
