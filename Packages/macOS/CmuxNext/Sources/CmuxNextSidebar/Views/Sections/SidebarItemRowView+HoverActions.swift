import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A workspace tile's hover controls, the ones a workspace row draws, in the same places (Leo 2026-11-23, ask
/// c-b5d3e0efb6: a pinned chat lost its close, its ⋮ moved and its unpin was not where the pin was; "no good reason
/// for these limitations"): the close ✕ (`onClose`) on the trailing column, the more button (`onMore`, the
/// workspace's own menu) left of it, and Unpin (`onUnpin`) left of that while the workspace is pinned, where the
/// row's Pin was. Only a row item that names an open workspace (`SidebarItemInfo.workspace`) shows them, under the
/// pointer or while its menu is open, never in edit mode (its ✕ removes the item instead).
extension SidebarItemRowView {
    /// Whether the controls show now.
    var showsHoverActions: Bool {
        info.workspace != nil && (isHovered || showsMenu) && !isEditing && !isRenaming && !style.isIconOnly && style != .favorite && style != .chip
    }

    /// Places the controls on hover and keeps the title and the trailing marks clear of them.
    func layoutHoverActions(in b: NSRect) {
        let shown = showsHoverActions
        // Home never closes (the store refuses `home_not_closable`), so its tile has no ✕, as its list row has none.
        let closable = info.workspaceRow?.isClosable ?? true
        if shown, closable, hoverClose == nil, onClose != nil {
            let button = SidebarIconButton.rowClose(label: Strings.closeButton)
            button.onPress = { [weak self] in self?.onClose?() }
            if let workspace = info.workspace { button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).close") }
            addSubview(button)
            hoverSwap.tag([button], .action, in: self)
            hoverClose = button
        }
        let closes = shown && closable && hoverClose != nil
        hoverClose?.isHidden = !closes
        // Last, shown or not: no two icons share a box (Leo 2026-11-22: "overlapping icons"), whatever the
        // alphas below say.
        defer { clearMarksMeetingIcons(keep: [hoverClose, hoverMore, hoverUnpin], marks: [rowBadge, badge, activity], fades: false) }
        hoverSwap.tag([rowBadge, badge, activity], .mark, in: self)
        if shown, hoverMore == nil, onMore != nil {
            let button = OverflowButton.rowControl(label: Strings.workspaceMenu)
            button.onPress = { [weak self] in self?.onMore?() }
            addSubview(button)
            hoverSwap.tag([button], .action, in: self)
            hoverMore = button
        }
        hoverMore?.isHidden = !shown
        // The more button whose menu is open stays lit after the pointer leaves for the menu (Leo 2026-10-26).
        hoverMore?.showsMenu = shown && showsMenu
        // The hovered controls replace every trailing mark, in every case (Leo 2026-11-22: "in all cases, the
        // hovered buttons should just replace the other ones"): the dot, the spinner and the status mark
        // all hide while the controls show, and none of them moves (no layout shift). An inline rename clears
        // them too: its editor runs to the trailing column (`titleEditMaxX`).
        let clears = shown || isRenaming
        if !isEditing {
            rowBadge.alphaValue = clears ? 0 : 1
            badge.alphaValue = clears ? 0 : 1
        }
        activity.alphaValue = clears ? 0 : 1
        // Unpin shows beside the more button while the controls show, unless the leading pin is its own Unpin (one pin per
        // row, Lucas 2026-12-01; `layoutPinToggle` runs first). A row drawn with its pin is pinned, whatever the predicate.
        let unpins = shown && hoverMore != nil && onUnpin != nil && pinToggle?.button.isHidden != false && (info.leadingPin || isPinned?() == true)
        if unpins, hoverUnpin == nil {
            // Unpin is an action, so it draws the struck-through pin, never the filled pinned mark (`applyPin`).
            let button = SidebarIconButton.rowControl(icon: .browserToolbarUnpin, label: Strings.unpinWorkspace)
            button.onPress = { [weak self] in self?.onUnpin?() }
            if let workspace = info.workspace { button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).pin") }
            addSubview(button)
            hoverSwap.tag([button], .action, in: self)
            hoverUnpin = button
        }
        hoverUnpin?.isHidden = !unpins
        guard shown, let hoverMore else { return }
        // As a workspace row: the ✕ takes the trailing column, where the dot or spinner it hides sat; the ⋮ one slot
        // in from it, the Unpin one more (the row's Pin slot). A row with no close puts the ⋮ on the column.
        let control = SidebarStyle.controlSize
        let column = SidebarStyle.trailingColumnFrame(rowWidth: b.width - SidebarStyle.horizontalInset, centerY: b.midY, side: control)
        if closes, let hoverClose {
            hoverClose.frame = column
            hoverMore.frame = column.offsetBy(dx: -SidebarStyle.trailingSlotPitch, dy: 0)
        } else {
            hoverMore.frame = column
        }
        var leading = hoverMore.frame.minX
        if unpins, let hoverUnpin {
            hoverUnpin.frame = hoverMore.frame.offsetBy(dx: -SidebarStyle.trailingSlotPitch, dy: 0)
            leading = hoverUnpin.frame.minX
        }
        title.frame.size.width = max(0, min(title.frame.width, leading - Metrics.space2 - title.frame.minX))
    }

    /// The menu the hover ⋮ opens: a workspace's own menu, the one its list row's ⋮ opens (a regular chat's, Unpin in
    /// Pin's place), for a workspace tile; the item's menu for any other item.
    func moreMenuTarget(item id: LayoutItemID) -> SidebarContextTarget {
        info.workspace.map { .workspaces([$0]) } ?? .layoutItem(id)
    }
}
