public import AppKit

/// Live data rows supplied by the host app (`CmuxNextApp`) into Browser More's submenus so
/// `History ▸` shows Recent Tabs with favicons and `Bookmarks ▸` shows the profile's bookmarks
/// and `Other Bookmarks ▸` folder (matching Helium).
@MainActor
public struct BrowserMoreMenuExtras {
    /// Live recently closed browser tabs and multi-tab windows (`N Tabs ▸`) for `History ▸`.
    public var historyRecentItems: [NSMenuItem]
    /// Live Bookmarks Bar items (with favicons / nested folders) for `Bookmarks ▸`.
    public var bookmarkBarItems: [NSMenuItem]
    /// Lazy `Other Bookmarks ▸` folder submenu item when the profile has Other Bookmarks.
    public var otherBookmarksItem: NSMenuItem?

    public init(
        historyRecentItems: [NSMenuItem] = [],
        bookmarkBarItems: [NSMenuItem] = [],
        otherBookmarksItem: NSMenuItem? = nil
    ) {
        self.historyRecentItems = historyRecentItems
        self.bookmarkBarItems = bookmarkBarItems
        self.otherBookmarksItem = otherBookmarksItem
    }
}

extension ActionRegistry {
    /// The browser toolbar's More (⋮) menu for the tab `tabKey`, matching Helium's 5-section layout
    /// with full icon column, flush submenus, section headers, and Helium-style Zoom row:
    ///
    /// 1. New Tab, New Window, New Incognito Window
    /// 2. History ▸, Downloads, Bookmarks ▸, Tab Groups ▸, Extensions, Delete Browsing Data…
    /// 3. Zoom (`− 100% + | ⛶`)
    /// 4. Print…, Find and Edit ▸, Cast, Save, and Share ▸ (Save and Share on WebKit), More Tools ▸
    /// 5. About cmux, Customize cmux, Settings
    ///
    /// Rows the tab cannot run drop out cleanly, and empty submenus collapse away.
    public func makeBrowserMoreMenu(tabKey: String, buttons: [ContextMenuEntry], chromium: Bool, toolsFooter: [NSMenuItem] = [],
                                    extras: BrowserMoreMenuExtras = BrowserMoreMenuExtras(),
                                    zoomRow: ([NSMenuItem]) -> NSMenuItem?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let rows = { (entries: [ContextMenuEntry]) in self.contextMenuItems(for: .browserPage, target: target, entries: entries) }

        let creation = rows([.action("newTab.default"), .action("newWindow"), .action("newIncognitoWindow")])

        let openHistoryRows = Self.retitled(
            rows([.action("browserShowHistory")]),
            ["browserShowHistory": BrowserMoreMenuStrings.openHistoryPage]
        )
        for item in openHistoryRows { item.image = rowIcon("clock.arrow.circlepath") }
        let historyRecentSection: [NSMenuItem]
        if !extras.historyRecentItems.isEmpty {
            historyRecentSection = [Self.sectionHeader(BrowserMoreMenuStrings.recentTabs)] + extras.historyRecentItems
        } else {
            historyRecentSection = rows([.action("reopenClosedBrowserPanel"), .action("recentlyClosed")])
        }
        let historyItem = submenu(
            title: BrowserMoreMenuStrings.history,
            symbol: "clock.arrow.circlepath",
            identifier: "cmux.browser.more.history",
            sections: [openHistoryRows, historyRecentSection]
        )

        let downloadsItem = rows([.action("browser.downloads.show")]).first.map {
            $0.title = BrowserMoreMenuStrings.downloads
            $0.image = rowIcon("arrow.down.to.line")
            return $0
        }

        let bookmarkAddRows = Self.retitled(
            rows([.action("bookmark.addPage"), .action("bookmark.addAllTabs")]),
            ["bookmark.addPage": BrowserMoreMenuStrings.bookmarkThisTab]
        )
        let bookmarkManageRows = Self.retitled(
            rows([.action("bookmark.toggleBar"), .action("bookmark.manager"), .action("bookmark.importFromBrowser")]),
            [
                "bookmark.manager": BrowserMoreMenuStrings.openBookmarksManager,
                "bookmark.importFromBrowser": BrowserMoreMenuStrings.importBookmarksAndSettings,
            ]
        )
        let bookmarkLiveSection: [NSMenuItem] = extras.bookmarkBarItems.isEmpty
            ? []
            : [Self.sectionHeader(BrowserMoreMenuStrings.bookmarks)] + extras.bookmarkBarItems
        let otherBookmarksSection: [NSMenuItem] = extras.otherBookmarksItem.map { [$0] } ?? []
        let bookmarksItem = submenu(
            title: BrowserMoreMenuStrings.bookmarks,
            symbol: "star",
            identifier: "cmux.browser.more.bookmarks",
            sections: [bookmarkAddRows, bookmarkManageRows, bookmarkLiveSection, otherBookmarksSection]
        )

        let createGroupRows = Self.retitled(
            rows([.action("tabGroup.create")]),
            ["tabGroup.create": BrowserMoreMenuStrings.createNewTabGroup]
        )
        let joinGroupRows = rows([.choices("tabGroup.addTab")]).filter { item in
            // Only keep `Add Tab to Group ▸` when at least one existing group can be joined (avoid duplicating Create New Tab Group).
            item.submenu?.items.contains { Self.menuRun(of: $0)?.id == "tabGroup.addTab" } == true
        }
        let savedGroupRows = rows([.action("tabGroup.reopenSaved")])
        let tabGroupsItem = submenu(
            title: BrowserMoreMenuStrings.tabGroups,
            symbol: "square.grid.2x2",
            identifier: "cmux.browser.more.tabGroups",
            sections: [createGroupRows + joinGroupRows, savedGroupRows]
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
        let findRows = rows([.action("find")])
        for item in findRows { item.image = rowIcon("doc.text.magnifyingglass") }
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

        let castRows = chromium ? [pageCommandItem("browser.cast", target: target)].compactMap(\.self) : []
        let saveRows = chromium ? [pageCommandItem("browser.savePageAs", target: target)].compactMap(\.self) : []
        let qrRows = chromium ? [pageCommandItem("browser.createQRCode", target: target, title: BrowserMoreMenuStrings.createQRCode)].compactMap(\.self) : []
        let copyLinkRows = Self.retitled(
            rows([.action("browser.copyURL")]),
            ["browser.copyURL": BrowserMoreMenuStrings.copyLink]
        )
        let screenshotRows = Self.retitled(
            rows([.action("browserScreenshotSection"), .action("browserScreenshotPage")]),
            [
                "browserScreenshotSection": BrowserMoreMenuStrings.takeScreenshot,
                "browserScreenshotPage": BrowserMoreMenuStrings.screenshotFullPage,
            ]
        )
        let openDefaultRows = rows([.action("palette.browserOpenDefault")])
        let shareBody = copyLinkRows + qrRows + screenshotRows + openDefaultRows
        let hasCastOrSave = !castRows.isEmpty || !saveRows.isEmpty
        let castSection = castRows.isEmpty ? [] : [Self.sectionHeader(BrowserMoreMenuStrings.castSection)] + castRows
        let saveSection = saveRows.isEmpty ? [] : [Self.sectionHeader(BrowserMoreMenuStrings.saveSection)] + saveRows
        let shareSection = shareBody.isEmpty ? [] : (hasCastOrSave ? [Self.sectionHeader(BrowserMoreMenuStrings.shareSection)] + shareBody : shareBody)
        let saveAndShareItem = submenu(
            title: castRows.isEmpty ? BrowserMoreMenuStrings.saveAndShare : BrowserMoreMenuStrings.castSaveAndShare,
            symbol: "square.and.arrow.down",
            identifier: "cmux.browser.more.saveAndShare",
            sections: [castSection, saveSection, shareSection]
        )

        let extraButtons = buttons.filter { entry in
            switch entry {
            case .action("browser.extensions.menu"), .action("toggleBrowserDeveloperTools"), .action("browser.profile.choose"):
                return false
            default:
                return true
            }
        }
        let tabSearchRows = Self.retitled(
            rows([.action("tab.search")]),
            ["tab.search": BrowserMoreMenuStrings.tabSearch]
        )
        let utilityRows = rows([.action("palette.openTaskManager"), .action("passwords.open"), .action("browserDevice"), .action("importFromBrowser")])
        let devToolsRows = Self.retitled(
            rows([.action("toggleBrowserDeveloperTools"), .action("showBrowserJavaScriptConsole"), .action("inspectBrowserElement")]),
            [
                "toggleBrowserDeveloperTools": BrowserMoreMenuStrings.developerTools,
                "showBrowserJavaScriptConsole": BrowserMoreMenuStrings.javaScriptConsole,
            ]
        )
        for item in devToolsRows where Self.menuRun(of: item)?.id == "toggleBrowserDeveloperTools" {
            item.image = rowIcon("chevron.left.forwardslash.chevron.right")
        }
        let cmuxBrowserRows = Self.retitled(
            rows([.action("toggleBrowserFocusMode"), .action(chromium ? "browser.openInWebKit" : "browser.openInChromium")] + extraButtons),
            ["toggleBrowserFocusMode": BrowserMoreMenuStrings.focusMode]
        )
        let moreToolsItem = submenu(
            title: BrowserMoreMenuStrings.moreTools,
            symbol: "briefcase",
            identifier: "cmux.browser.more.tools",
            sections: [tabSearchRows, utilityRows, devToolsRows, cmuxBrowserRows, toolsFooter]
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

    /// Compact 1-row Zoom popover menu opened from the omnibar's `140%` zoom pill (`[ − ] 140% [ + ] | [ ↺ ]`).
    public func makeBrowserZoomMenu(tabKey: String, zoomRow: ([NSMenuItem]) -> NSMenuItem?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let zoom = contextMenuItems(for: .browserPage, target: target,
                                    entries: [.action("browserZoomOut"), .action("browserZoomIn"), .action("browserZoomReset")])
        let menu = NSMenu()
        if zoom.count == 3, let item = zoomRow(zoom) {
            if item.image == nil { item.image = rowIcon("plus.magnifyingglass") }
            menu.addItem(item)
        }
        return menu
    }

    /// System, Light and Dark, each running `browserTheme`; the current scheme is checked.
    public func makeBrowserThemeMenu(target: ActionTargetRef) -> NSMenu {
        let built = makeContextMenu(for: .browserPage, target: target, entries: [.choices("browserTheme")])
        guard let item = built.items.first, let submenu = item.submenu else { return built }
        item.submenu = nil
        return submenu
    }

    /// Builds a Chromium page-command menu item (`browser.savePageAs`, `browser.cast`, `browser.createQRCode`)
    /// with implied `[.browserFocused, .webViewFocused]` so clicking it from the More menu works even when the
    /// omnibar or another pane currently holds keyboard focus.
    private func pageCommandItem(_ id: ActionID, target: ActionTargetRef, title: String? = nil) -> NSMenuItem? {
        let implied: ActionContext = [.browserFocused, .webViewFocused]
        let effective = context.union(implied)
        let invocation = ActionInvocation(target: target)
        guard let descriptor = descriptor(for: id),
              isAvailable(descriptor.id, in: effective),
              !ActionTargetVisibility.isHidden(id, invocation: invocation, in: self),
              let item = makeMenuItem(for: id) else { return nil }
        let payload = ActionMenuPayload(id: descriptor.id, target: target, arguments: [:], implied: implied)
        payload.menu = .browserPage
        item.representedObject = payload
        item.image = rowIcon(descriptor.symbol)
        if let title { item.title = title }
        return item
    }

    private static func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return .sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.identifier = NSUserInterfaceItemIdentifier("cmux.browser.more.section.header")
        return item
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
    /// Skips section headers (`NSMenuItem.sectionHeader`) which have no icon column.
    private func ensureSubmenuRowIcons(_ menu: NSMenu) {
        let rows = menu.items.filter { item in
            guard !item.isSeparatorItem, item.view == nil else { return false }
            if #available(macOS 14.0, *), item.isSectionHeader { return false }
            return true
        }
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

    /// `items` with the menu-only titles `titles` gives by the action each runs.
    private static func retitled(_ items: [NSMenuItem], _ titles: [ActionID: String]) -> [NSMenuItem] {
        for item in items {
            let id = menuRun(of: item)?.id ?? (item.representedObject as? String).map { ActionID(rawValue: $0) }
            if let id, let title = titles[id] { item.title = title }
        }
        return items
    }
}
