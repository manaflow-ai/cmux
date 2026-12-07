public import AppKit

extension ActionRegistry {
    /// The browser toolbar's More (⋮) menu for the tab `tabKey`, laid out as a flat Atlas-style utility list
    /// (the App draws it on cmux's glass): short sections of plain text rows with no icon column:
    /// Zoom stepper; Find in Page, Print…, Take Screenshot; History, Downloads, Bookmarks, Passwords;
    /// Developer Tools, Open in Default Browser, Toolbar Buttons (`toolsFooter` / Show in Toolbar); Settings….
    /// Rows the tab cannot run drop out.
    ///
    /// - Parameters:
    ///   - tabKey: the tab every row runs on.
    ///   - buttons: retained for caller compatibility.
    ///   - chromium: retained for caller compatibility.
    ///   - toolsFooter: toolbar button visibility rows (the App's Show in Toolbar).
    ///   - zoomRow: makes the zoom row from its three items (only when all three can show); nil leaves it out.
    public func makeBrowserMoreMenu(tabKey: String, buttons: [ContextMenuEntry], chromium: Bool, toolsFooter: [NSMenuItem] = [],
                                    zoomRow: ([NSMenuItem]) -> NSMenuItem?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let rows = { (entries: [ContextMenuEntry]) in self.contextMenuItems(for: .browserPage, target: target, entries: entries) }
        let zoom = rows([.action("browserZoomOut"), .action("browserZoomIn"), .action("browserZoomReset")])
        let sections: [[NSMenuItem]] = [
            (zoom.count == 3 ? zoomRow(zoom) : nil).map { [$0] } ?? [],
            Self.retitled(rows([.action("find"), .action("browserPrint"), .action("browserScreenshotSection")]),
                          ["find": BrowserMoreMenuStrings.findInPage, "browserScreenshotSection": BrowserMoreMenuStrings.takeScreenshot]),
            Self.retitled(rows([.action("browserShowHistory"), .action("browser.downloads.show"),
                                .action("bookmark.manager"), .action("passwords.open")]),
                          ["browserShowHistory": BrowserMoreMenuStrings.history,
                           "browser.downloads.show": BrowserMoreMenuStrings.downloads,
                           "bookmark.manager": BrowserMoreMenuStrings.bookmarks]),
            Self.retitled(rows([.action("toggleBrowserDeveloperTools"), .action("palette.browserOpenDefault")]),
                          ["toggleBrowserDeveloperTools": BrowserMoreMenuStrings.developerTools]) + toolsFooter,
            rows([.action("openSettings")]),
        ]
        let menu = NSMenu()
        for section in sections where !section.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            section.forEach(menu.addItem)
        }
        Self.dropIcons(menu)
        return menu
    }

    /// System, Light and Dark, each running `browserTheme`; the current scheme is checked.
    public func makeBrowserThemeMenu(target: ActionTargetRef) -> NSMenu {
        let built = makeContextMenu(for: .browserPage, target: target, entries: [.choices("browserTheme")])
        guard let item = built.items.first, let submenu = item.submenu else { return built }
        item.submenu = nil
        return submenu
    }

    /// `items` with the menu-only titles `titles` gives by the action each runs (Find… reads Find in Page here).
    private static func retitled(_ items: [NSMenuItem], _ titles: [ActionID: String]) -> [NSMenuItem] {
        for item in items {
            let id = menuRun(of: item)?.id ?? (item.representedObject as? String).map { ActionID(rawValue: $0) }
            if let id, let title = titles[id] { item.title = title }
        }
        return items
    }

    /// Atlas's rows are plain text: no icon column in the menu or its submenus. A row's icon is still its
    /// action's in the palette.
    private static func dropIcons(_ menu: NSMenu) {
        for item in menu.items {
            item.image = nil
            if let submenu = item.submenu { dropIcons(submenu) }
        }
    }
}
