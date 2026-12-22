import AppKit
import CmuxNextDesign
import QuartzCore

/// Quiet native tree-row styling and presence layout for selectable group rows (for example, expandable project
/// channels in the primary sidebar). Kept as a standalone helper struct so `GroupHeaderRowView` stays within its
/// god-type budget and default workspace groups remain 100% untouched.
@MainActor
final class GroupHeaderChannelLook {
    var isSelectableRow = false
    let presenceDots = PresenceDotsView()

    init(host: NSView) {
        presenceDots.isHidden = true
        host.addSubview(presenceDots)
    }

    func reset() {
        isSelectableRow = false
        presenceDots.configure([])
    }

    func configure(isSelectableRow: Bool, presence: [SidebarPresence]) {
        self.isSelectableRow = isSelectableRow
        presenceDots.configure(isSelectableRow ? presence : [])
    }

    /// Generous hit box for the trailing disclosure chevron so clicking it toggles expand/collapse while clicking
    /// anywhere else on the row selects and opens the channel.
    func chevronHitFrame(chevronFrame: CGRect, rowBounds: NSRect) -> NSRect {
        let width = max(26, chevronFrame.width + Metrics.space3)
        return NSRect(x: max(0, rowBounds.width - width - Metrics.space1), y: 0, width: width + Metrics.space1, height: rowBounds.height)
    }

    /// Paints a selectable tree row in current cmux style: quiet primary title (constant regular weight), secondary
    /// `#` icon and disclosure chevron, subtle hover fill, and native `Palette.selectionFill` when selected.
    func paint(in header: GroupHeaderRowView, tokens: ThemeTokens, archived: Bool) {
        let alpha: CGFloat = archived ? SidebarStyle.archivedAlpha : 1
        let quiet = tokens.textSecondary.nsColor.withAlphaComponent(alpha)
        let selectedInk = tokens.textPrimary.nsColor.withAlphaComponent(alpha)
        header.rim.isHidden = true
        header.dot.isHidden = true
        header.name.textColor = SidebarStyle.nameInk(.title, archived: archived)
        header.count.textColor = SidebarStyle.TextInk.tertiary.color
        header.glyph.symbolInk = header.isSelected ? selectedInk : quiet
        header.pin.contentTintColor = quiet
        header.moreButton.tintOverride = quiet
        header.addButton.tintOverride = quiet
        header.pinButton.tintOverride = quiet
        ChromeHover.paint(header.pill, nil, animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        header.pill.borderWidth = 0
        header.layer?.borderColor = tokens.focusRing.nsColor.cgColor
        header.layer?.borderWidth = header.isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
        header.layer?.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
        let fill: NSColor? = header.isSelected || header.isDropTarget
            ? Palette.selectionFill
            : (header.isHovered && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : nil)
        header.paintFill(fill)
    }

    /// Places quiet presence dots immediately left of `trailing`, hiding them gracefully on narrow sidebars so the
    /// channel name always keeps at least 76 pt of readable room.
    func layoutPresence(trailing: CGFloat, nameStartX: CGFloat, height: CGFloat) -> CGFloat {
        guard isSelectableRow, !presenceDots.presence.isEmpty else {
            presenceDots.isHidden = true
            return trailing
        }
        let width = presenceDots.preferredWidth
        let candidateX = trailing - width
        guard candidateX - nameStartX >= 76 else {
            presenceDots.isHidden = true
            return trailing
        }
        presenceDots.isHidden = false
        presenceDots.frame = NSRect(x: candidateX, y: (height - SidebarStyle.dotSize) / 2, width: width, height: SidebarStyle.dotSize)
        return candidateX - Metrics.space2
    }
}
