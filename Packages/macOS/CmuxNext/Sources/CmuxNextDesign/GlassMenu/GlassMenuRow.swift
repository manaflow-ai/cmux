import AppKit

/// One line of a ``GlassMenu``: an item, or a separator (`item` nil).
struct GlassMenuRow {
    let item: NSMenuItem?

    /// The visible rows of `menu`: no hidden items, no item with a view of its own (the native header
    /// rows stay in `NSMenu`s), no separator first, last or twice (cmux-design-core `menu.rows`).
    static func rows(of menu: NSMenu) -> [GlassMenuRow] {
        let items = menu.items
        let picks: [Int?] = DesignCore.value("menu.rows", ItemsRequest(items: items.map(Item.init)), else: [])
        return picks.map { GlassMenuRow(item: $0.map { items[$0] }) }
    }

    /// The enabled, visible item of `menu` (or of one of its submenus) whose key equivalent `event`
    /// presses, as `NSMenu.performKeyEquivalent(with:)` finds it: the same key, ignoring case, and
    /// the same Command, Option, Control and Shift (an uppercase key equivalent implies Shift).
    static func item(matching event: NSEvent, in menu: NSMenu) -> NSMenuItem? {
        guard event.type == .keyDown, let pressed = event.charactersIgnoringModifiers?.lowercased(), !pressed.isEmpty
        else { return nil }
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let flags = event.modifierFlags.intersection(relevant)
        for item in menu.items where !item.isHidden && !item.isAlternate && !item.isSeparatorItem {
            if let submenu = item.submenu {
                submenu.update()
                if let found = Self.item(matching: event, in: submenu) { return found }
                continue
            }
            let key = item.keyEquivalent
            guard !key.isEmpty, item.isEnabled, key.lowercased() == pressed else { continue }
            var wanted = item.keyEquivalentModifierMask.intersection(relevant)
            if key != key.lowercased() { wanted.insert(.shift) }
            if wanted == flags { return item }
        }
        return nil
    }

    /// `item`'s shortcut as the menu draws it (⌘, for Settings), or nil without one (cmux-design-core
    /// `menu.shortcut`).
    static func shortcut(_ item: NSMenuItem) -> String? {
        guard !item.keyEquivalent.isEmpty else { return nil }
        return DesignCore.value("menu.shortcut", ShortcutRequest(keyEquivalent: item.keyEquivalent,
                                                                 modifiers: Modifiers(item.keyEquivalentModifierMask)),
                                else: nil)
    }

    /// The Command, Option, Control and Shift flags (`menu::rows::Modifiers`).
    private nonisolated struct Modifiers: Encodable {
        let command, option, control, shift: Bool

        init(_ mask: NSEvent.ModifierFlags) {
            command = mask.contains(.command)
            option = mask.contains(.option)
            control = mask.contains(.control)
            shift = mask.contains(.shift)
        }
    }

    /// An item as the row rules read it (`menu::rows::MenuItem`).
    private nonisolated struct Item: Encodable {
        let hidden, separator, hasView: Bool

        @MainActor init(_ item: NSMenuItem) {
            hidden = item.isHidden || item.isAlternate
            separator = item.isSeparatorItem
            // Keep MenuIdentityHeaderView (rename field + color swatches); skip arbitrary NSMenuItem custom views.
            hasView = item.view != nil && !(item.view is MenuIdentityHeaderView)
        }
    }

    private nonisolated struct ItemsRequest: Encodable { let items: [Item] }

    private nonisolated struct ShortcutRequest: Encodable {
        let keyEquivalent: String
        let modifiers: Modifiers
    }
}
