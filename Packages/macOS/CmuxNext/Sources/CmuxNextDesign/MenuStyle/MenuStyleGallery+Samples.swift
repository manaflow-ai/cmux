import AppKit

/// The gallery's sample menus (``MenuStyleGallerySample``): the menus in Lawrence's screenshots of 2026-12-03,
/// with rows that do nothing.
extension MenuStyleGallery {
    static func menu(for sample: Sample, target: MenuStyleGalleryTarget) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                 enabled: Bool = true, state: NSControl.StateValue = .off, submenu: [String]? = nil) {
            let item = NSMenuItem(title: title, action: enabled ? #selector(MenuStyleGalleryTarget.noop(_:)) : nil, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            item.isEnabled = enabled
            item.state = state
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            if let submenu {
                let sub = NSMenu()
                submenu.forEach { sub.addItem(withTitle: $0, action: #selector(MenuStyleGalleryTarget.noop(_:)), keyEquivalent: "").target = target }
                item.submenu = sub
            }
            menu.addItem(item)
        }
        func separator() { menu.addItem(.separator()) }
        switch sample {
        case .workspaceMenu:
            add("Pin Workspace", "pin")
            add("New Workspace Below", "plus.square.on.square")
            add("Ask Chief About This…", "sparkles")
            add("Move Workspace to New Window", "macwindow")
            add("Move Workspace to Space", "square.stack.3d.up", submenu: ["Space 1", "Space 2", "New Space…"])
            separator()
            add("Move Workspace to Group", "folder", submenu: ["Nightly & CI", "Menus", "New Group…"])
            separator()
            add("Copy", "doc.on.doc", submenu: ["Name", "Path", "Link"])
            add("More", "ellipsis.circle", submenu: ["Mark as Unread", "Duplicate", "Archive"])
            separator()
            add("Close Workspace", "xmark", key: "w", modifiers: [.command, .shift])
        case .off, .groupMenu:
            add("New Workspace in Group", "plus")
            add("Move to New Window", "macwindow")
            add("Close All in Group", "xmark")
            separator()
            add("Pin Group", "pin")
            add("Move to Top", "arrow.up.to.line")
            add("Sort", "arrow.up.arrow.down", submenu: ["Manual", "Name", "Recent"])
            separator()
            add("Ungroup", "rectangle.3.group")
            add("Delete Group", "trash")
        case .browserMenu:
            add("Find in Page…", "magnifyingglass", key: "f")
            add("Print…", "printer", key: "p")
            separator()
            add("Emulate Device", "iphone")
            add("Take Screenshot", "camera.viewfinder")
            add("Import", "square.and.arrow.down")
            separator()
            add("Passwords", "key")
            add("Downloads", "arrow.down.circle", key: "j", modifiers: [.command, .shift])
            add("History", "clock", key: "y")
            add("Clear History…", "clock.arrow.circlepath")
            add("Tools", "wrench.and.screwdriver", submenu: ["Developer Tools", "View Source", "Task Manager"])
            separator()
            add("Settings…", "gearshape", key: ",")
        case .accountMenu:
            add("Lawrence Chen", "person.crop.circle", enabled: false)
            separator()
            add("Default", "person", state: .on)
            add("Work", "briefcase")
            add("Workspaces", "rectangle.stack", submenu: ["Move Linux CI off Freestyle", "Menu redesign"])
            separator()
            add("Rename Browser Profile…", "pencil")
            add("Accounts…", "person.2")
            separator()
            add("Sign Out", "rectangle.portrait.and.arrow.right")
        case .pageInfo:
            add("Connection is secure", "lock")
            add("Cookies and site data", "list.bullet.rectangle")
            add("Site settings", "slider.horizontal.3")
            separator()
            add("About this page", "info.circle")
        case .extensions:
            add("1Password", "key.fill")
            add("Bitwarden", "shield.lefthalf.filled")
            add("uBlock Origin", "hand.raised")
            separator()
            add("Manage Extensions", "puzzlepiece.extension")
            add("Get Extensions", "bag")
        case .chief:
            add("Details", "info.circle")
            add("Runs on this Mac", "desktopcomputer")
            add("Diagnostics", "stethoscope")
            separator()
            add("Edit Chief…", "pencil")
        }
        if sample.hasHeader {
            menu.insertItem(headerItem(name: sample == .groupMenu ? "Nightly & CI" : "Tahoe 26.6 cmux NEXT crash rate",
                                       current: sample == .groupMenu ? .red : nil, target: target), at: 0)
        }
        return menu
    }

    /// The name box and colors the sidebar puts on top of its workspace and group menus (the app's
    /// `MenuIdentityHeader`), with rows that do nothing.
    static func headerItem(name: String, current: GroupColor?, target: MenuStyleGalleryTarget) -> NSMenuItem {
        let colors = GroupColor.allCases
        let choices = colors.map { color in
            let item = NSMenuItem(title: color.rawValue.capitalized, action: #selector(MenuStyleGalleryTarget.noop(_:)), keyEquivalent: "")
            item.target = target
            return item
        }
        let clear = NSMenuItem(title: "No Color", action: #selector(MenuStyleGalleryTarget.noop(_:)), keyEquivalent: "")
        clear.target = target
        let field = MenuNameField(name: name, placeholder: "Name", onRename: { _ in })
        let strip = MenuSwatchStrip(title: "Color", choices: choices, colors: colors, current: current, clear: clear,
                                    clearIsCurrent: current == nil)
        let item = NSMenuItem()
        item.view = MenuIdentityHeaderView(field: field, strip: strip)
        return item
    }
}
