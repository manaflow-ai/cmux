import AppKit
@testable import CmuxNextActions
import Testing

/// The browser More (⋮) menu matches Helium's 5-section layout with icons on every row:
/// creation (New Tab, New Window, New Incognito Window); browser data (History, Downloads, Bookmarks,
/// Tab Groups, Extensions, Delete Browsing Data…); Zoom stepper; page actions & tools (Print…,
/// Find and Edit, Save and Share, More Tools); and app rows (About cmux, Customize cmux, Settings).
@MainActor
struct BrowserMoreMenuLayoutTests {
    private static let bound: [ActionID] = [
        "newTab.default", "newWindow", "newIncognitoWindow",
        "browserShowHistory", "recentlyClosed", "history.reopen", "history.clear",
        "browser.downloads.show",
        "bookmark.addPage", "bookmark.manager", "bookmark.toggleBar", "bookmark.importFromBrowser", "bookmark.export",
        "tabGroup.create", "tabGroup.addTab", "tabGroup.reopenSaved",
        "browser.extensions.manage", "browserProfile.clearBrowsingData",
        "browserZoomOut", "browserZoomIn", "browserZoomReset", "toggleFullScreen",
        "browserPrint", "find", "findNext", "browser.findPrevious",
        "browser.copyURL", "browserScreenshotSection", "browserScreenshotPage", "palette.browserOpenDefault",
        "toggleBrowserDeveloperTools", "showBrowserJavaScriptConsole", "inspectBrowserElement",
        "passwords.open", "browserDevice", "palette.openTaskManager", "importFromBrowser",
        "toggleBrowserFocusMode", "browser.openInWebKit", "browser.openInChromium",
        "about", "appearance.customize", "openSettings", "browser.profile.choose",
    ]

    private static func menu(buttons: [ContextMenuEntry] = [], toolsFooter: [NSMenuItem] = []) -> NSMenu {
        let registry = ActionRegistry.standard()
        for id in bound { registry.bind(id) {} }
        return registry.makeBrowserMoreMenu(tabKey: "tab-1", buttons: buttons, chromium: true, toolsFooter: toolsFooter) { parts in
            #expect(parts.count == 4, "Zoom row receives Zoom Out, Zoom In, Actual Size, and Toggle Full Screen")
            let item = NSMenuItem(title: "Zoom", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "plus.magnifyingglass", accessibilityDescription: nil)
            return item
        }
    }

    /// Top level, section by section ("|" a separator), matching Helium's 5 sections.
    private static func outline(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "|" : $0.title }
    }

    @Test func theTopLevelMatchesHeliumFiveSectionsWithIcons() throws {
        let menu = Self.menu()
        #expect(Self.outline(menu) == [
            "New Tab", "New Window", "New Incognito Window", "|",
            "History", "Downloads", "Bookmarks", "Tab Groups", "Extensions", "Delete Browsing Data…", "|",
            "Zoom", "|",
            "Print…", "Find and Edit", "Save and Share", "More Tools", "|",
            "About cmux", "Customize cmux", "Settings",
        ])
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil },
                "every top-level More row carries an icon")

        let history = try #require(menu.items.first { $0.title == "History" }?.submenu)
        #expect(Self.outline(history) == ["Show Browser History", "Recently Closed…", "Reopen Last Closed Item", "|", "Clear History…"])

        let bookmarks = try #require(menu.items.first { $0.title == "Bookmarks" }?.submenu)
        #expect(Self.outline(bookmarks) == [
            "Bookmark This Page", "Bookmark Manager", "Show Bookmarks Bar", "|",
            "Import Bookmarks from Browser…", "Export Bookmarks…",
        ])

        let findAndEdit = try #require(menu.items.first { $0.title == "Find and Edit" }?.submenu)
        #expect(Self.outline(findAndEdit) == ["Find in Page", "Find Next", "Find Previous in Page", "|", "Cut", "Copy", "Paste"])

        let saveAndShare = try #require(menu.items.first { $0.title == "Save and Share" }?.submenu)
        #expect(Self.outline(saveAndShare) == ["Copy Page URL", "Take Screenshot", "Screenshot Full Page", "|", "Open in Default Browser"])

        let deleteData = try #require(menu.items.first { $0.title == "Delete Browsing Data…" })
        #expect(ActionRegistry.menuRun(of: deleteData)?.id == "browserProfile.clearBrowsingData")
        #expect(deleteData.attributedTitle == nil, "Delete Browsing Data stays neutral ink like Helium")
    }

    @Test func showInToolbarSitsAtBottomOfMoreToolsWithIcon() throws {
        let footer = NSMenuItem(title: "Show in Toolbar", action: nil, keyEquivalent: "")
        footer.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        let menu = Self.menu(buttons: [.action("browser.profile.choose")], toolsFooter: [footer])
        let moreTools = try #require(menu.items.first { $0.title == "More Tools" }?.submenu)
        let titles = Self.outline(moreTools)
        #expect(titles.contains("Developer Tools"))
        #expect(!titles.contains("Choose Browser Profile…"), "Profile already has its own toolbar button")
        #expect(moreTools.items.last === footer)
        #expect(footer.image != nil, "Show in Toolbar keeps its pin icon")
    }
}
