import AppKit

/// Native Snooze preset popup menu and triage keybindings (`s`, `z`) for a Priority row.
extension SidebarPriorityRowView {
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
        let now = Date()
        let menu = NSMenu()
        for choice in SnoozeChoice.menuChoices(now: now) {
            let hint = choice.menuHint(now: now)
            let label = hint.map { "\(choice.menuTitle)  \($0)" } ?? choice.menuTitle
            let item = NSMenuItem(title: label, action: #selector(pickSnoozePreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = SnoozeChoiceBox(choice)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let custom = NSMenuItem(title: Strings.snoozeCustom, action: #selector(pickSnoozeCustom(_:)), keyEquivalent: "")
        custom.target = self
        menu.addItem(custom)
        let anchor = fromKeyboard ? NSPoint(x: bounds.maxX - 180, y: bounds.maxY) : NSPoint(x: snoozeButtonOriginX, y: snoozeButtonMaxY + 2)
        menu.popUp(positioning: nil, at: anchor, in: self)
    }

    @objc private func pickSnoozePreset(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? SnoozeChoiceBox else { return }
        onAction?(.snoozeChoice(entry.id, box.choice))
    }

    @objc private func pickSnoozeCustom(_ sender: NSMenuItem) {
        onAction?(.snoozeCustom(entry.id))
    }
}
