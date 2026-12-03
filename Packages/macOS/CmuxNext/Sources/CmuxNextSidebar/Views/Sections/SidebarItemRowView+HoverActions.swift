import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A pinned workspace tile's hover controls: the same cluster, in the same places, as any workspace row's
/// (`WorkspaceRowView`, `sidebar.rowCloseSpot` `end`): the pin, the menu ⋮, and the close ✕ on the trailing column.
/// Leo, 2026-11-23: "you cant click the button to unpin ... there's then no other buttons other than the ellipsis,
/// which 1. no longer has the same behaviour as a regular chat. 2. is fucking displaced because the close cross was
/// gone. why was it gone? no good fucking reason." The pin is the pinned mark: filled while pinned, and a press unpins.
/// Only a row item that names an open workspace (`SidebarItemInfo.workspace`) shows them, under the pointer or while
/// its menu is open, never in edit mode (its ✕ removes the item instead).
extension SidebarItemRowView {
    /// Whether the controls show now.
    var showsHoverActions: Bool {
        info.workspace != nil && (isHovered || showsMenu) && !isEditing && !style.isIconOnly && style != .favorite && style != .chip
    }

    /// Places the controls on hover and keeps the title and the trailing marks clear of them.
    func layoutHoverActions(in b: NSRect) {
        let shown = showsHoverActions
        if shown, hoverMore == nil, onMore != nil {
            let button = OverflowButton.rowControl(label: Strings.workspaceMenu)
            button.onPress = { [weak self] in self?.onMore?() }
            if let workspace = info.workspace { button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).more") }
            addSubview(button)
            hoverMore = button
        }
        hoverMore?.isHidden = !shown
        // The more button whose menu is open stays lit after the pointer leaves for the menu (Leo 2026-10-26).
        hoverMore?.showsMenu = shown && showsMenu
        // The hovered controls replace every trailing mark, in every case (Leo 2026-11-22: "in all cases, the
        // hovered buttons should just replace the other ones"): the dot, the spinner, the status mark and the
        // task count all hide while the controls show, and none of them moves (no layout shift).
        if !isEditing {
            rowBadge.alphaValue = shown ? 0 : 1
            badge.alphaValue = shown ? 0 : 1
        }
        activity.alphaValue = shown ? 0 : 1
        taskCount.alphaValue = shown ? 0 : 1
        let closes = shown && onCloseWorkspace != nil
        if closes, hoverClose == nil {
            let button = SidebarIconButton.rowClose(label: Strings.closeButton)
            button.onPress = { [weak self] in self?.onCloseWorkspace?() }
            if let workspace = info.workspace { button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).close") }
            addSubview(button)
            hoverClose = button
        }
        hoverClose?.isHidden = !closes
        // The pin shows beside the more button, read only while the controls show (a tile at rest asks nothing).
        let pinned = shown && onUnpin != nil ? isPinned?() : nil
        if pinned != nil, hoverUnpin == nil {
            let button = SidebarIconButton.rowControl(icon: .statePinned, label: Strings.unpinWorkspace)
            button.onPress = { [weak self] in self?.onUnpin?() }
            if let workspace = info.workspace { button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).pin") }
            addSubview(button)
            hoverUnpin = button
        }
        hoverUnpin?.isHidden = pinned == nil
        if let pinned, let hoverUnpin { Self.applyPin(hoverUnpin, pinned: pinned) }
        guard shown else { return }
        // ✕ on the trailing column, ⋮ one slot left of it, the pin one slot left of that: a workspace row's places.
        let control = SidebarStyle.controlSize
        let rowWidth = b.width - SidebarStyle.horizontalInset
        var slot = 0
        var leading = CGFloat.greatestFiniteMagnitude
        for button in [closes ? hoverClose : nil, hoverMore, pinned != nil ? hoverUnpin : nil] as [NSView?] {
            guard let button else { continue }
            button.frame = SidebarStyle.trailingColumnFrame(rowWidth: rowWidth, centerY: b.midY, side: control, slot: slot)
            leading = button.frame.minX
            slot += 1
        }
        guard slot > 0 else { return }
        title.frame.size.width = max(0, min(title.frame.width, leading - Metrics.space2 - title.frame.minX))
    }

    /// The hover pin is the pin state: filled while pinned (a press unpins), the outline pin while not (a press pins).
    /// One look with every workspace row's (`WorkspaceRowView.applyPin`).
    static func applyPin(_ button: SidebarIconButton, pinned: Bool) {
        button.icon = pinned ? .statePinned : .actionPin
        button.iconStyle = pinned ? .solid : .line
        button.label = pinned ? Strings.unpinWorkspace : Strings.pinWorkspace
    }
}
