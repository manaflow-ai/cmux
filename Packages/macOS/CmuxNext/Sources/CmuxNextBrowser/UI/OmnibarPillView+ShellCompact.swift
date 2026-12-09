import AppKit
import CmuxNextDesign
import QuartzCore

extension OmnibarPillView {
    /// Compact omnibar sitting in the tab row in Shell or Connected Tab Sheet: matches the active tab's fill and border.
    var isShellCompactTab: Bool {
        look.material == .off && look.backgroundOpacity == 0
            && BrowserTabRowField.isInTabRow(self)
            && CornerFlush.isShellActive
    }

    /// Resolved fill, border, and shadow for `state` when ``isShellCompactTab`` is active (theme-scoped).
    func shellCompactStyle() -> (fill: NSColor, borderWidth: CGFloat, borderColor: CGColor?, shadowColor: CGColor?) {
        switch state {
        case .idle:
            let pill = ShellActiveTabPill.compactOmnibar(highlighted: (tabFillShare ?? 1) >= 1, hovering: isHovering)
            return (pill.fill, pill.borderWidth, pill.border.cgColor, pill.shadowOpacity > 0 ? Palette.shadow.cgColor : nil)
        case .editing:
            return (Palette.elevatedBackground, 0, nil, nil)
        case .card:
            return (OmnibarStyle.cardFill, 0, nil, nil)
        }
    }

    /// Applies the active tab pill shadow on the unflipped omnibar layer while idle in Shell compact mode.
    func applyShellCompactShadow(radius: CGFloat) -> Bool {
        guard isShellCompactTab, state == .idle else { return false }
        let pill = performWithTheme { ShellActiveTabPill.compactOmnibar(highlighted: (tabFillShare ?? 1) >= 1) }
        layer?.shadowOpacity = pill.shadowOpacity
        layer?.shadowRadius = pill.shadowRadius
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        // Leave shadowPath nil so Core Animation derives shadow alpha from the translucent fill (matching TabCell),
        // rather than painting a solid black shadow rect behind the translucent pill.
        layer?.shadowPath = nil
        return pill.shadowOpacity > 0
    }
}
