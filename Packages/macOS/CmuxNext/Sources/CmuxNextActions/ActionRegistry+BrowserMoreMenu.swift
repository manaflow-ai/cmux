public import AppKit

extension ActionRegistry {
    /// The browser toolbar's More (⋮) menu for the tab `tabKey`, matching Helium's 5-section layout
    /// with full icon column and Helium-style Zoom row (drawn on cmux's glass with `.browserMore`):
    ///
    /// 1. New Tab, New Window, New Incognito Window
    /// 2. History ▸, Downloads, Bookmarks ▸, Tab Groups ▸, Extensions, Delete Browsing Data…
    /// 3. Zoom (`− 100% + | ⛶`)
    /// 4. Print…, Find and Edit ▸, Save and Share ▸, More Tools ▸
    /// 5. About cmux, Customize cmux, Settings
    ///
    /// Rows the tab cannot run drop out cleanly, and empty submenus collapse away.
    ///
    /// - Parameters:
    ///   - tabKey: the tab every row runs on.
    ///   - buttons: hidden toolbar buttons (e.g. Media Controls, Browser Theme) placed under More Tools.
    ///   - chromium: whether the tab uses Chromium (offers Open in WebKit, else Open in Chromium).
    ///   - toolsFooter: toolbar button visibility rows (the App's Show in Toolbar), placed at the bottom of More Tools.
    ///   - zoomRow: makes the zoom row from `[zoomOut, zoomIn, zoomReset]` plus optional `toggleFullScreen`; nil leaves it out.
    public func makeBrowserMoreMenu(tabKey: String, buttons: [ContextMenuEntry], chromium: Bool, toolsFooter: [NSMenuItem] = [],
                                    zoomRow: ([NSMenuItem]) -> NSMenuItem?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let rows = { (entries: [ContextMenuEntry]) in self.contextMenuItems(for: .browserPage, target: target, entries: entries) }

        let creation = rows([.action("newTab.default"), .action("newWindow"), .action("newIncognitoWindow")])

        let historyItem = submenu(
            title: BrowserMoreMenuStrings.history,
            symbol: "clock.arrow.circlepath",
            identifier: "cmux.browser.more.history",
            sections: [
                rows([.action("browserShowHistory"), .action("recentlyClosed"), .action("history.reopen")]),
                rows([.action("history.clear")]),
            ]
        )
        let downloadsItem = rows([.action("browser.downloads.show")]).first.map {
            $0.title = BrowserMoreMenuStrings.downloads
            $0.image = rowIcon("arrow.down.to.line")
            return $0
        }
        let bookmarksItem = submenu(
            title: BrowserMoreMenuStrings.bookmarks,
            symbol: "star",
            identifier: "cmux.browser.more.bookmarks",
            sections: [
                rows([.action("bookmark.addPage"), .action("bookmark.manager"), .action("bookmark.toggleBar")]),
                rows([.action("bookmark.importFromBrowser"), .action("bookmark.export")]),
            ]
        )
        let tabGroupsItem = submenu(
            title: BrowserMoreMenuStrings.tabGroups,
            symbol: "square.grid.2x2",
            identifier: "cmux.browser.more.tabGroups",
            sections: [
                rows([.action("tabGroup.create"), .choices("tabGroup.addTab"), .action("tabGroup.reopenSaved")]),
            ]
        )
        let extensionsItem = (rows([.action("browser.extensions.manage")]).first
            ?? rows([.action("browser.extensions.menu")]).first).map {
            $0.title = BrowserMoreMenuStrings.extensions
            $0.image = rowIcon("puzzlepiece.extension")
            return $0
        }
        let deleteDataItem = (rows([.action("browserProfile.clearBrowsingData")]).first
            ?? rows([.action("history.clear")]).first).map {
            $0.title = BrowserMoreMenuStrings.deleteBrowsingData
            $0.attributedTitle = nil
            $0.image = rowIcon("trash")
            return $0
        }
        let dataSection: [NSMenuItem] = [
            historyItem, downloadsItem, bookmarksItem, tabGroupsItem, extensionsItem, deleteDataItem,
        ].compactMap(\.self)

        let zoom = rows([.action("browserZoomOut"), .action("browserZoomIn"), .action("browserZoomReset")])
        let zoomSection: [NSMenuItem] = (zoom.count == 3 ? zoomRow(zoom + rows([.action("toggleFullScreen")])) : nil).map { item in
            if item.image == nil { item.image = rowIcon("plus.magnifyingglass") }
            return [item]
        } ?? []

        let printItem = rows([.action("browserPrint")]).first
        let findRows = Self.retitled(
            rows([.action("find"), .action("findNext"), .action("browser.findPrevious")]),
            ["find": BrowserMoreMenuStrings.findInPage]
        )
        let findAndEditItem = findRows.isEmpty ? nil : submenu(
            title: BrowserMoreMenuStrings.findAndEdit,
            symbol: "doc.text.magnifyingglass",
            identifier: "cmux.browser.more.findAndEdit",
            sections: [
                findRows,
                [
                    nativeEditItem(title: BrowserMoreMenuStrings.cut, action: #selector(NSText.cut(_:)), key: "x", symbol: "scissors"),
                    nativeEditItem(title: BrowserMoreMenuStrings.copy, action: #selector(NSText.copy(_:)), key: "c", symbol: "doc.on.doc"),
                    nativeEditItem(title: BrowserMoreMenuStrings.paste, action: #selector(NSText.paste(_:)), key: "v", symbol: "doc.on.clipboard"),
                ],
            ]
        )
        let saveAndShareItem = submenu(
            title: BrowserMoreMenuStrings.saveAndShare,
            symbol: "square.and.arrow.down",
            identifier: "cmux.browser.more.saveAndShare",
            sections: [
                Self.retitled(
                    rows([.action("browser.copyURL"), .action("browserScreenshotSection"), .action("browserScreenshotPage")]),
                    [
                        "browserScreenshotSection": BrowserMoreMenuStrings.takeScreenshot,
                        "browserScreenshotPage": BrowserMoreMenuStrings.screenshotFullPage,
                    ]
                ),
                rows([.action("palette.browserOpenDefault")]),
            ]
        )
        let extraButtons = buttons.filter { entry in
            switch entry {
            case .action("browser.extensions.menu"), .action("toggleBrowserDeveloperTools"), .action("browser.profile.choose"):
                return false
            default:
                return true
            }
        }
        let moreToolsItem = submenu(
            title: BrowserMoreMenuStrings.moreTools,
            symbol: "briefcase",
            identifier: "cmux.browser.more.tools",
            sections: [
                Self.retitled(
                    rows([.action("toggleBrowserDeveloperTools"), .action("showBrowserJavaScriptConsole"), .action("inspectBrowserElement")]),
                    [
                        "toggleBrowserDeveloperTools": BrowserMoreMenuStrings.developerTools,
                        "showBrowserJavaScriptConsole": BrowserMoreMenuStrings.javaScriptConsole,
                    ]
                ),
                rows([.action("passwords.open"), .action("browserDevice"), .action("palette.openTaskManager"), .action("importFromBrowser")]),
                Self.retitled(
                    rows([.action("toggleBrowserFocusMode"), .action(chromium ? "browser.openInWebKit" : "browser.openInChromium")] + extraButtons),
                    ["toggleBrowserFocusMode": BrowserMoreMenuStrings.focusMode]
                ),
                toolsFooter,
            ]
        )
        let toolsSection: [NSMenuItem] = [printItem, findAndEditItem, saveAndShareItem, moreToolsItem].compactMap(\.self)

        let appSection = Self.retitled(
            rows([.action("about"), .action("appearance.customize"), .action("openSettings")]),
            [
                "appearance.customize": BrowserMoreMenuStrings.customizeCmux,
                "openSettings": BrowserMoreMenuStrings.settings,
            ]
        )
        for item in appSection where Self.menuRun(of: item)?.id == "appearance.customize" {
            item.image = rowIcon("pencil")
        }

        let sections: [[NSMenuItem]] = [creation, dataSection, zoomSection, toolsSection, appSection]
        let menu = NSMenu()
        for section in sections where !section.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            section.forEach(menu.addItem)
        }
        ensureSubmenuRowIcons(menu)
        return menu
    }

    /// System, Light and Dark, each running `browserTheme`; the current scheme is checked.
    public func makeBrowserThemeMenu(target: ActionTargetRef) -> NSMenu {
        let built = makeContextMenu(for: .browserPage, target: target, entries: [.choices("browserTheme")])
        guard let item = built.items.first, let submenu = item.submenu else { return built }
        item.submenu = nil
        return submenu
    }

    private func submenu(title: String, symbol: String, identifier: String, sections: [[NSMenuItem]]) -> NSMenuItem? {
        let nonEmpty = sections.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        let sub = NSMenu(title: title)
        sub.autoenablesItems = true
        for section in nonEmpty {
            if !sub.items.isEmpty { sub.addItem(.separator()) }
            section.forEach(sub.addItem)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        item.image = rowIcon(symbol)
        item.submenu = sub
        return item
    }

    private func nativeEditItem(title: String, action: Selector, key: String, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = [.command]
        item.image = rowIcon(symbol)
        return item
    }

    /// Ensures choice submenus (like `Add Tab to Group` and `Browser Theme`) carry their catalog
    /// symbol so no icon-column menu mixes icon and iconless rows (`MenuIconColumnTests`).
    private func ensureSubmenuRowIcons(_ menu: NSMenu) {
        let rows = menu.items.filter { !$0.isSeparatorItem && $0.view == nil }
        let hasIcons = rows.contains { $0.image != nil }
        for item in rows {
            if hasIcons, item.image == nil {
                if let firstChild = item.submenu?.items.first(where: { !$0.isSeparatorItem }),
                   let id = Self.menuRun(of: firstChild)?.id,
                   let symbol = descriptor(for: id)?.symbol, !symbol.isEmpty {
                    item.image = rowIcon(symbol)
                } else if let id = Self.menuRun(of: item)?.id,
                          let symbol = descriptor(for: id)?.symbol, !symbol.isEmpty {
                    item.image = rowIcon(symbol)
                } else {
                    item.image = rowIcon("ellipsis.circle")
                }
            }
            if let sub = item.submenu { ensureSubmenuRowIcons(sub) }
        }
    }

    /// `items` with the menu-only titles `titles` gives by the action each runs (Find… reads Find in Page here).
    private static func retitled(_ items: [NSMenuItem], _ titles: [ActionID: String]) -> [NSMenuItem] {
        for item in items {
            let id = menuRun(of: item)?.id ?? (item.representedObject as? String).map { ActionID(rawValue: $0) }
            if let id, let title = titles[id] { item.title = title }
        }
        return items
    }
}
