public import AppKit

extension ActionRegistry {
    /// Renders the declared right-click menu for `context`
    /// (`ContextMenuCatalog`). Actions that do not apply are hidden; unbound
    /// or disabled ones are shown disabled; runs of separators collapse.
    /// Items pass `target` to the handler. `implied` adds focus facts the
    /// target itself establishes (a right-clicked browser tab is a browser
    /// even while a terminal has focus); they only show rows. The menu's own
    /// facts (`impliedContext(for:)`) also enable and run its items
    /// (`ActionMenuPayload.implied`): a Files row runs the explorer's actions
    /// while a terminal has the keyboard. `arguments` go to every item's run
    /// (a right-clicked link's `url`). Without `entries` the menu is the person's
    /// arrangement (``contextMenuEntries(for:removing:)``). `customize` ends it with
    /// Customize Menu…; nil does so for a whole menu (no `entries`), not for rows a caller
    /// takes into another menu. `machineID` names the machine that owns `target` (a forked or SSH
    /// machine keeps its ids): every row is shown, titled and run against that machine only.
    public func makeContextMenu(
        for context: ActionMenuContext,
        target: ActionTargetRef? = nil,
        entries: [ContextMenuEntry]? = nil,
        implied: ActionContext = [],
        arguments: [String: ActionValue] = [:],
        customize: Bool? = nil,
        machineID: String? = nil
    ) -> NSMenu {
        let runFacts = Self.impliedContext(for: context)
        let effective = self.context.union(runFacts).union(implied)
        let menu = NSMenu()
        menu.autoenablesItems = true
        let shown = entries ?? contextMenuEntries(for: context), labels = ContextMenuCatalog.shared.labels(for: context)
        let items = menuItems(shown, target: target, context: effective, implied: runFacts, arguments: arguments, labels: labels,
                              machineID: machineID, menu: context)
        (contextMenuStyleV2 ? styleV2(items) : items).forEach(menu.addItem)
        if customize ?? (entries == nil) { appendCustomizeItem(to: menu, for: context, target: target) }
        return menu
    }

    /// `makeContextMenu`'s rows without Customize Menu…, detached for another menu to take (a pane's own).
    public func contextMenuItems(for context: ActionMenuContext, target: ActionTargetRef? = nil,
                                 entries: [ContextMenuEntry]? = nil, machineID: String? = nil) -> [NSMenuItem] {
        let menu = makeContextMenu(for: context, target: target, entries: entries, customize: false, machineID: machineID)
        let items = menu.items
        menu.removeAllItems()
        return items
    }

    /// Chat `chat`'s sidebar Priority row rows (Mark as Read, Pin, Snooze, Archive: the catalog's
    /// `priorityRow` placements on its `agent-chat:` target), for a pane's menu on a link, name or
    /// sender that names it. None while the row's actions cannot run: the sidebar then has no such row.
    public func priorityRowItems(chat: String) -> [NSMenuItem] {
        guard unavailableReason(for: "sidebar.priority.markRead") == nil else { return [] }
        return contextMenuItems(for: .priorityRow, target: ActionTargetRef(kind: .agentChat, id: chat))
    }

    /// One row of `context`'s menu whose arguments are known only when the menu opens (Open
    /// With's apps, one row per app): it runs `id` with `arguments` and the menu's facts, like
    /// a catalog row. Nil when `id` is not in the catalog or an administrator turned it off.
    public func makeContextMenuItem(for id: ActionID, in context: ActionMenuContext, target: ActionTargetRef? = nil,
                                    arguments: [String: ActionValue] = [:], title: String? = nil) -> NSMenuItem? {
        makeArgumentMenuItem(for: id, target: target, arguments: arguments, implied: Self.impliedContext(for: context), title: title)
    }

    /// A row of a menu that is not a right-click context menu (the titlebar Back / Forward list) whose
    /// arguments are known only when it opens: it runs `id` with `arguments`, like a catalog row. Nil when
    /// `id` is not in the catalog or an administrator turned it off.
    public func makeArgumentMenuItem(for id: ActionID, target: ActionTargetRef? = nil, arguments: [String: ActionValue] = [:],
                                     implied: ActionContext = [], title: String? = nil) -> NSMenuItem? {
        guard let descriptor = descriptor(for: id), ActionFeature.turnedOff(descriptor, in: disabledFeatures) == nil,
              let item = makeMenuItem(for: id) else { return nil }
        item.representedObject = ActionMenuPayload(id: descriptor.id, target: target, arguments: arguments, implied: implied)
        item.keyEquivalent = ""
        item.keyEquivalentModifierMask = []
        if let title { item.title = title }
        return item
    }

    /// Items for one main menu: every action whose `mainMenu` is `menu`, in
    /// catalog order, with a separator between categories.
    public func makeMainMenuItems(for menu: ActionMainMenu) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        var lastCategory: ActionCategory?
        for descriptor in descriptors where descriptor.mainMenu == menu {
            if let lastCategory, lastCategory != descriptor.category { items.append(.separator()) }
            lastCategory = descriptor.category
            if let item = makeMenuItem(for: descriptor.id) { items.append(item) }
        }
        return items
    }

    /// Focus facts a right-click implies (right-clicking a page means a
    /// browser is the target even if a terminal has focus).
    nonisolated static func impliedContext(for context: ActionMenuContext) -> ActionContext {
        MenuChoiceRules.impliedContext(for: context)
    }

    private func menuItems(_ entries: [ContextMenuEntry], target: ActionTargetRef?, context: ActionContext, implied: ActionContext,
                           arguments: [String: ActionValue], labels: [ActionID: String] = [:], machineID: String? = nil,
                           menu: ActionMenuContext? = nil) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        for entry in entries {
            switch entry {
            case .separator:
                if let last = items.last, !last.isSeparatorItem { items.append(.separator()) }
            case .action(let id):
                var invocation = ActionInvocation(target: target, arguments: arguments)
                invocation.targetMachineID = machineID
                guard let descriptor = descriptor(for: id), isAvailable(descriptor.id, in: context),
                      !ActionTargetVisibility.isHidden(id, invocation: invocation, in: self), let item = makeMenuItem(for: id) else { continue }
                let payload = ActionMenuPayload(id: descriptor.id, target: target, arguments: arguments, implied: implied)
                payload.targetMachineID = machineID
                payload.menu = menu
                item.representedObject = payload
                item.image = rowIcon(descriptor.symbol)
                // A row whose job another action's key does on the selected object shows that key (Mark as Unread: Toggle Unread).
                if let source = ContextMenuEssentials.sharedShortcuts[id], let shortcut = effectiveShortcut(for: source) {
                    (item.keyEquivalent, item.keyEquivalentModifierMask) = (shortcut.key, shortcut.modifiers)
                }
                // A menu-only short title (the palette keeps the action's title).
                if let label = labels[id] { item.title = label }
                // Built per click: names the target's change (Pin or Unpin, over the label), says why it is disabled.
                ActionTargetTitles.decorate(item, id: descriptor.id, invocation: invocation, in: self)
                if item.isEnabled { rowSubmenus.attach(to: item, id: descriptor.id, target: target, machineID: machineID) }
                items.append(item)
            case .submenu(let id, let children):
                let childItems = menuItems(children, target: target, context: context, implied: implied, arguments: arguments, labels: labels,
                                           machineID: machineID, menu: menu)
                guard !childItems.isEmpty, let title = labels[id] ?? title(for: id) else { continue }
                let item = NSMenuItem(title: title.droppingEllipsis, action: nil, keyEquivalent: "")
                item.image = descriptor(for: id).flatMap { rowIcon($0.symbol) }
                let submenu = NSMenu(title: item.title)
                childItems.forEach(submenu.addItem)
                item.submenu = submenu
                items.append(item)
            case .folder(let folder, let children):
                let childItems = menuItems(children, target: target, context: context, implied: implied, arguments: arguments, labels: labels,
                                           machineID: machineID, menu: menu)
                guard childItems.contains(where: { !$0.isSeparatorItem }) else { continue }
                let item = NSMenuItem(title: folder.title, action: nil, keyEquivalent: "")
                item.image = rowIcon(folder.symbol)
                item.identifier = NSUserInterfaceItemIdentifier(ContextMenuLayout.folderKey(folder))
                let submenu = NSMenu(title: folder.title)
                childItems.forEach(submenu.addItem)
                item.submenu = submenu
                items.append(item)
            case .group(let group, let children):
                // The person's own submenu (Settings > Menus): their title, a folder's icon so it lines up with the rows beside it.
                let childItems = menuItems(children, target: target, context: context, implied: implied, arguments: arguments, labels: labels,
                                           machineID: machineID, menu: menu)
                guard childItems.contains(where: { !$0.isSeparatorItem }) else { continue }
                let item = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
                item.image = rowIcon("folder")
                let submenu = NSMenu(title: group.title)
                childItems.forEach(submenu.addItem)
                item.submenu = submenu
                items.append(item)
            case .choices(let id):
                guard let descriptor = descriptor(for: id), isAvailable(descriptor.id, in: context),
                      !ActionTargetVisibility.isHidden(id, invocation: ActionInvocation(target: target, arguments: arguments), in: self),
                      let item = makeChoicesItem(for: descriptor, target: target, in: context, arguments: arguments)
                else { continue }
                if let machineID { scope(item, toMachine: machineID) }
                item.image = rowIcon(descriptor.symbol)
                if let label = labels[id] { item.title = label.droppingEllipsis }
                items.append(item)
            }
        }
        while items.last?.isSeparatorItem == true { items.removeLast() }
        return items
    }
}

extension ActionRegistry {
    /// `items` with the catalog's folders moved to the end, after a separator, and no separator left
    /// doubled or at either end: a page menu ends on Developer Tools, below the rows the host adds
    /// after the catalog's (Share…), as Safari ends its page menu on Inspect Element (Lucas 2026-12-08).
    public static func foldersLast(_ items: [NSMenuItem]) -> [NSMenuItem] {
        ContextMenuArrangement.foldersLast(items)
    }

    /// `experiments.menuStyleV2`'s content rules for a right-click menu (the NSMenu stays native;
    /// Lawrence 2026-10-23: nothing custom besides the icons). Per separator group, icons are all or
    /// none: a group that mixes drops its icons, since a row without an icon has no symbol to fill
    /// with and the titles then share one column. Destructive rows (`isDestructive`) end the menu in
    /// their own group with a red title. Submenu rows stay where they are; their menus get the same
    /// rules. One pass over the rows.
    func styleV2(_ items: [NSMenuItem]) -> [NSMenuItem] {
        ContextMenuArrangement.styleV2(items, isDestructive: { descriptor(for: $0)?.isDestructive == true })
    }

    /// Gives every run in `item` and its submenus the machine that owns their target.
    func scope(_ item: NSMenuItem, toMachine machineID: String) {
        (item.representedObject as? ActionMenuPayload)?.targetMachineID = machineID
        if let submenu = item.submenu { choiceCoordinators.object(forKey: submenu)?.machineID = machineID }
        item.submenu?.items.forEach { self.scope($0, toMachine: machineID) }
    }

    /// A catalog row's icon: the icon pack's drawing for its symbol when the App gave one (``symbolOverride``: the
    /// fork mark for `arrow.branch`, as the palette and hand-built menus draw it), else ``menuIcon(_:)``.
    func rowIcon(_ symbol: String) -> NSImage? {
        guard symbol != "command" else { return nil }
        return symbolOverride?(symbol, NSFont.menuFont(ofSize: 0).pointSize) ?? menuIcons.symbol(named: symbol)
    }

    /// A right-click row's icon: its action's SF Symbol as a template, inked like the row's text.
    /// Nil for `ActionDescriptor`'s default symbol (`command`), so a row without its own icon shows none.
    static func menuIcon(_ symbol: String) -> NSImage? {
        // The menu font's size, as `NSImage.menuSymbol` (CmuxNextDesign) sizes every hand-built row's symbol.
        let configuration = NSImage.SymbolConfiguration(pointSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular, scale: .medium)
        guard symbol != "command",
              let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        else { return nil }
        image.isTemplate = true
        return image
    }
}

@MainActor
private enum ContextMenuArrangement {
    static func foldersLast(_ items: [NSMenuItem]) -> [NSMenuItem] {
        var rows: [NSMenuItem] = []
        var folders: [NSMenuItem] = []
        rows.reserveCapacity(items.count)
        for item in items {
            if item.identifier?.rawValue.hasPrefix(ContextMenuLayout.folderKeyPrefix) == true {
                folders.append(item)
            } else {
                if item.isSeparatorItem, rows.last?.isSeparatorItem ?? true { continue }
                rows.append(item)
            }
        }
        guard !folders.isEmpty else { return items }
        if rows.last?.isSeparatorItem == true { rows.removeLast() }
        if rows.isEmpty { return folders }
        rows.append(.separator())
        rows.append(contentsOf: folders)
        return rows
    }

    static func styleV2(_ items: [NSMenuItem], isDestructive: (ActionID) -> Bool) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        result.reserveCapacity(items.count)
        var current: [NSMenuItem] = []
        var hasIcon = false
        var hasNoIcon = false
        var destructive: [NSMenuItem] = []
        var destructiveHasIcon = false
        var destructiveHasNoIcon = false
        let menuFont = NSFont.menuFont(ofSize: 0)

        func flush(_ group: inout [NSMenuItem], mixed: Bool) {
            guard !group.isEmpty else { return }
            if mixed {
                for item in group { item.image = nil }
            }
            if !result.isEmpty { result.append(.separator()) }
            result.append(contentsOf: group)
            group.removeAll(keepingCapacity: true)
        }

        for item in items {
            if item.isSeparatorItem {
                flush(&current, mixed: hasIcon && hasNoIcon)
                hasIcon = false
                hasNoIcon = false
                continue
            }
            // A choices submenu that fills itself as it opens (a delegate) keeps its rows as they are.
            if let submenu = item.submenu, submenu.delegate == nil {
                let rows = styleV2(submenu.items, isDestructive: isDestructive)
                submenu.removeAllItems()
                rows.forEach(submenu.addItem)
            }
            if let payload = item.representedObject as? ActionMenuPayload, isDestructive(payload.id) {
                item.attributedTitle = NSAttributedString(string: item.title, attributes: [
                    .foregroundColor: NSColor.systemRed, .font: menuFont,
                ])
                if item.image != nil { destructiveHasIcon = true } else { destructiveHasNoIcon = true }
                destructive.append(item)
            } else {
                if item.image != nil { hasIcon = true } else { hasNoIcon = true }
                current.append(item)
            }
        }
        flush(&current, mixed: hasIcon && hasNoIcon)
        flush(&destructive, mixed: destructiveHasIcon && destructiveHasNoIcon)
        return result
    }
}

private extension String {
    /// A submenu row drops the title's ellipsis.
    var droppingEllipsis: String { hasSuffix("…") ? String(dropLast()) : self }
}
