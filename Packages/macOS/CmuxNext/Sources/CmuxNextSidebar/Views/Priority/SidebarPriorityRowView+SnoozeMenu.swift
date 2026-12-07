import AppKit
import CmuxNextIcons

/// Shared menu item tag identifying the ActionRegistry-built Snooze presets submenu.
public struct SidebarPrioritySnoozeMenuTag {
    public init() {}
    public static let submenu = 0x534E5A01
}

/// Native Snooze preset popup menu, left-side pin layout, and triage keybindings (`s`, `z`) for a Priority row.
extension SidebarPriorityRowView {
    /// Places the pin control on the LEFT over the leading icon column (matching pinned tiles from #73048 and freeing
    /// the trailing side for snooze, settle, and archive). Pinned rows show a filled pin at rest and flip to Unpin on
    /// hover; unpinned rows keep their agent mark at rest and swap to an outline Pin on hover.
    func layoutLeadingPin(inset: CGFloat, pad: CGFloat, lineHeight: CGFloat, button: CGFloat) {
        let showsPin = entry.pinned || isHovered
        agentIcon.isHidden = showsPin
        pin.isHidden = !showsPin
        guard showsPin else { return }
        if entry.pinned {
            pin.icon = isHovered ? .browserToolbarUnpin : .statePinned
            pin.iconStyle = isHovered ? .line : .solid
            pin.label = Strings.priorityUnpin
        } else {
            pin.icon = .actionPin
            pin.iconStyle = .line
            pin.label = Strings.priorityPin
        }
        let scale = window?.backingScaleFactor ?? 2
        let side = max(button, SidebarStyle.controlSize)
        let centerX = SidebarStyle.iconColumnCenterX(leading: inset)
        let x = max(0, SidebarStyle.pixelSnapped(centerX - side / 2, scale: scale))
        let y = SidebarStyle.pixelSnapped(pad + (lineHeight - side) / 2, scale: scale)
        pin.frame = NSRect(x: x, y: y, width: side, height: side)
    }

    static func priorityChipLine(for entry: SidebarPriorityEntry, now: Date, statusWords: Bool) -> String {
        let base = visibleChipText(entry.state, now: now, statusWords: statusWords)
        return base.isEmpty && entry.wokeFromSnooze ? Strings.priorityWoke : base
    }

    func handleTriageKey(_ event: NSEvent) -> Bool {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "s":
            onAction?(.settle(entry.id))
            return true
        case "z":
            presentSnoozeMenu(fromKeyboard: true)
            return true
        default:
            return false
        }
    }

    func presentSnoozeMenu(fromKeyboard: Bool = false) {
        let sidebar = sequence(first: superview, next: { $0?.superview }).lazy.compactMap { $0 as? SidebarView }.first
        guard let contextMenu = sidebar?.contextMenuProvider?(.priorityChat(entry.id)),
              let root = contextMenu.items.first(where: { $0.tag == SidebarPrioritySnoozeMenuTag.submenu && $0.submenu != nil }),
              let submenu = root.submenu else {
            onAction?(.snoozeChoice(entry.id, .oneHour))
            return
        }
        root.submenu = nil
        let anchor = fromKeyboard ? NSPoint(x: bounds.maxX - 180, y: bounds.maxY) : NSPoint(x: snoozeButtonOriginX, y: snoozeButtonMaxY + 2)
        submenu.popUp(positioning: nil, at: anchor, in: self)
    }
}
