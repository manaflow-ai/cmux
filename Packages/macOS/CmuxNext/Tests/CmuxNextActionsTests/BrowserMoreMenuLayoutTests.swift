import AppKit
@testable import CmuxNextActions
import Testing

/// The browser More (⋮) menu matches Helium's 5-section layout and submenu structure with icons on
/// every row: creation (New Tab, New Window, New Incognito Window); browser data (History, Downloads,
/// Bookmarks, Tab Groups, Extensions, Delete Browsing Data…); Zoom stepper; page actions & tools
/// (Print…, Find and Edit, Cast/Save/Share, More Tools); and app rows (About cmux, Customize cmux, Settings).
@MainActor
struct BrowserMoreMenuLayoutTests {
    private static let bound: [ActionID] = [
        "newTab.default", "newWindow", "newIncognitoWindow",
        "browserShowHistory", "reopenClosedBrowserPanel", "recentlyClosed", "history.reopen", "history.clear",
        "browser.downloads.show",
        "bookmark.addPage", "bookmark.addAllTabs", "bookmark.manager", "bookmark.toggleBar", "bookmark.importFromBrowser",
        "tabGroup.create", "tabGroup.addTab", "tabGroup.reopenSaved",
        "browser.extensions.manage", "browserProfile.clearBrowsingData",
        "browserZoomOut", "browserZoomIn", "browserZoomReset", "toggleFullScreen",
        "browserPrint", "find",
        "browser.cast", "browser.savePageAs", "browser.createQRCode",
        "browser.copyURL", "browserScreenshotSection", "browserScreenshotPage", "palette.browserOpenDefault",
        "tab.search", "toggleBrowserDeveloperTools", "showBrowserJavaScriptConsole", "inspectBrowserElement",
        "passwords.open", "browserDevice", "palette.openTaskManager", "importFromBrowser",
        "toggleBrowserFocusMode", "browser.openInWebKit", "browser.openInChromium",
        "about", "appearance.customize", "openSettings", "browser.profile.choose",
    ]

    private static func menu(buttons: [ContextMenuEntry] = [], toolsFooter: [NSMenuItem] = [],
                             chromium: Bool = true, extras: BrowserMoreMenuExtras = BrowserMoreMenuExtras()) -> NSMenu {
        let registry = ActionRegistry.standard()
        for id in bound { registry.bind(id) {} }
        return registry.makeBrowserMoreMenu(tabKey: "tab-1", buttons: buttons, chromium: chromium,
                                            toolsFooter: toolsFooter, extras: extras) { parts in
            #expect(parts.count == 4, "Zoom row receives Zoom Out, Zoom In, Actual Size, and Toggle Full Screen")
            let item = NSMenuItem(title: "Zoom", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "plus.magnifyingglass", accessibilityDescription: nil)
            return item
        }
    }

    /// Top level or submenu outline ("|" a separator, "[Title]" a section header).
    private static func outline(_ menu: NSMenu) -> [String] {
        menu.items.map { item in
            if item.isSeparatorItem { return "|" }
            if #available(macOS 14.0, *), item.isSectionHeader { return "[\(item.title)]" }
            return item.title
        }
    }

    @Test func theTopLevelAndSubmenusMatchHeliumLayoutWithIcons() throws {
        let menu = Self.menu()
        #expect(Self.outline(menu) == [
            "New Tab", "New Window", "New Incognito Window", "|",
            "History", "Downloads", "Bookmarks", "Tab Groups", "Extensions", "Delete Browsing Data…", "|",
            "Zoom", "|",
            "Print…", "Find and Edit", "Cast, Save, and Share", "More Tools", "|",
            "About cmux", "Customize cmux", "Settings",
        ])
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil },
                "every top-level More row carries an icon")

        let history = try #require(menu.items.first { $0.title == "History" }?.submenu)
        #expect(Self.outline(history) == ["Open History Page", "|", "Reopen Last Closed Tab", "Recently Closed…"])

        let bookmarks = try #require(menu.items.first { $0.title == "Bookmarks" }?.submenu)
        #expect(Self.outline(bookmarks) == [
            "Bookmark This Tab…", "Bookmark All Tabs…", "|",
            "Show Bookmarks Bar", "Open Bookmarks Manager", "Import Bookmarks and Settings…",
        ])

        let tabGroups = try #require(menu.items.first { $0.title == "Tab Groups" }?.submenu)
        #expect(Self.outline(tabGroups) == ["Create New Tab Group", "|", "Reopen Saved Tab Group…"])

        let findAndEdit = try #require(menu.items.first { $0.title == "Find and Edit" }?.submenu)
        #expect(Self.outline(findAndEdit) == ["Find…", "|", "Cut", "Copy", "Paste"])

        let saveAndShare = try #require(menu.items.first { $0.title == "Cast, Save, and Share" }?.submenu)
        #expect(Self.outline(saveAndShare) == [
            "[Cast]", "Cast…", "|",
            "[Save]", "Save Page As…", "|",
            "[Share]", "Copy Link", "Create QR Code", "Take Screenshot", "Screenshot Full Page", "Open in Default Browser",
        ])
        if #available(macOS 14.0, *) {
            #expect(saveAndShare.items.filter(\.isSectionHeader).allSatisfy { $0.image == nil },
                    "section headers never receive fallback icons")
        }

        let deleteData = try #require(menu.items.first { $0.title == "Delete Browsing Data…" })
        #expect(ActionRegistry.menuRun(of: deleteData)?.id == "browserProfile.clearBrowsingData")
        #expect(deleteData.attributedTitle == nil, "Delete Browsing Data stays neutral ink like Helium")
    }

    @Test func webKitFallsBackToSaveAndShareWithoutChromiumOnlyPageCommands() throws {
        let menu = Self.menu(chromium: false)
        let saveAndShare = try #require(menu.items.first { $0.title == "Save and Share" }?.submenu)
        #expect(Self.outline(saveAndShare) == ["Copy Link", "Take Screenshot", "Screenshot Full Page", "Open in Default Browser"])
    }

    @Test func liveHistoryAndBookmarkExtrasRenderUnderHeliumSectionHeaders() throws {
        let recent = NSMenuItem(title: "Gmail", action: nil, keyEquivalent: "t")
        recent.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        let bookmark = NSMenuItem(title: "g0", action: nil, keyEquivalent: "")
        bookmark.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        let other = NSMenuItem(title: "Other Bookmarks", action: nil, keyEquivalent: "")
        other.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        let menu = Self.menu(extras: BrowserMoreMenuExtras(
            historyRecentItems: [recent],
            bookmarkBarItems: [bookmark],
            otherBookmarksItem: other
        ))
        let history = try #require(menu.items.first { $0.title == "History" }?.submenu)
        #expect(Self.outline(history) == ["Open History Page", "|", "[Recent Tabs]", "Gmail"])

        let bookmarks = try #require(menu.items.first { $0.title == "Bookmarks" }?.submenu)
        #expect(Self.outline(bookmarks) == [
            "Bookmark This Tab…", "Bookmark All Tabs…", "|",
            "Show Bookmarks Bar", "Open Bookmarks Manager", "Import Bookmarks and Settings…", "|",
            "[Bookmarks]", "g0", "|",
            "Other Bookmarks",
        ])
    }

    @Test func showInToolbarAndTabSearchInMoreTools() throws {
        let footer = NSMenuItem(title: "Show in Toolbar", action: nil, keyEquivalent: "")
        footer.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        let menu = Self.menu(buttons: [.action("browser.profile.choose")], toolsFooter: [footer])
        let moreTools = try #require(menu.items.first { $0.title == "More Tools" }?.submenu)
        let titles = Self.outline(moreTools)
        #expect(titles.first == "Tab Search")
        #expect(titles.contains("Task Manager"))
        #expect(titles.contains("Developer Tools"))
        #expect(!titles.contains("Choose Browser Profile…"), "Profile already has its own toolbar button")
        #expect(moreTools.items.last === footer)
        #expect(footer.image != nil, "Show in Toolbar keeps its pin icon")
    }

    @Test func makeBrowserMoreMenuExtrasBuildsRecentTabsAndLazyBookmarkFolders() throws {
        let registry = ActionRegistry.standard()
        for id in Self.bound + ["openBrowser", "bookmark.open", "bookmark.openAll"] { registry.bind(id) {} }
        let extras = registry.makeBrowserMoreMenuExtras(
            recentClosed: [
                BrowserMoreMenuRecentEntry(historyID: "daemon:1", tabs: [.init(title: "Gmail", url: "https://mail.google.com")]),
                BrowserMoreMenuRecentEntry(historyID: "daemon:2", tabs: [
                    .init(title: "Docs", url: "https://docs.example.com", profileID: "work"),
                    .init(title: "News", url: "https://news.example.com"),
                ]),
            ],
            favicon: { _, _ in nil },
            bookmarkProfile: "default",
            barRootID: "bar",
            otherRootID: "other",
            otherBookmarksTitle: "Other Bookmarks",
            emptyFolderTitle: "(empty)",
            openAllTitle: { "Open All (\($0))" },
            bookmarkChildren: { folder in
                switch folder {
                case "bar": return [BrowserMoreMenuBookmarkNode(id: "b1", title: "g0", url: URL(string: "https://mail.google.com"), isFolder: false)]
                case "other": return [
                    BrowserMoreMenuBookmarkNode(id: "b2", title: "Alpha", url: URL(string: "https://alpha.example.com"), isFolder: false),
                    BrowserMoreMenuBookmarkNode(id: "b3", title: "Beta", url: URL(string: "https://beta.example.com"), isFolder: false),
                ]
                default: return []
                }
            }
        )
        #expect(extras.historyRecentItems.count == 2)
        #expect(extras.historyRecentItems[0].title == "Gmail")
        #expect(extras.historyRecentItems[0].keyEquivalent == "t")
        #expect(extras.historyRecentItems[0].keyEquivalentModifierMask == [.shift, .command])
        #expect(extras.historyRecentItems[1].title == "2 Tabs")
        let groupSub = try #require(extras.historyRecentItems[1].submenu)
        #expect(Self.outline(groupSub) == ["Restore All Tabs", "|", "Docs", "News"])
        #expect(ActionRegistry.menuRun(of: groupSub.items[2])?.arguments["profile"] == .string("work"))

        #expect(extras.bookmarkBarItems.map(\.title) == ["g0"])
        let other = try #require(extras.otherBookmarksItem)
        let otherSub = try #require(other.submenu)
        otherSub.delegate?.menuNeedsUpdate?(otherSub)
        #expect(Self.outline(otherSub) == ["Alpha", "Beta", "|", "Open All (2)"])
        #expect(ActionRegistry.menuRun(of: otherSub.items.last!)?.id == "bookmark.openAll")
    }
}
