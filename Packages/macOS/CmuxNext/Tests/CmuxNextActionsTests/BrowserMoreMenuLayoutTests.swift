import AppKit
@testable import CmuxNextActions
import Testing

/// The browser More (⋮) menu is a flat Atlas-style utility list: Zoom stepper, page tools, browser data,
/// developer/toolbar rows, and Settings…, with no icon column and no nested Tools junk drawer.
@MainActor
struct BrowserMoreMenuLayoutTests {
    private static let bound: [ActionID] = [
        "find", "browserPrint", "browserZoomOut", "browserZoomIn", "browserZoomReset", "browserDevice",
        "browserScreenshotPage", "browserScreenshotSection", "bookmark.manager", "browserShowHistory",
        "browser.downloads.show", "passwords.open", "browser.extensions.manage", "importFromBrowser", "history.clear",
        "splitBrowserRight", "toggleBrowserFocusMode", "toggleBrowserDeveloperTools", "palette.browserOpenDefault",
        "browser.openInWebKit", "tabGroup.create", "tabGroup.addTab", "openSettings", "browser.profile.choose",
    ]

    private static func menu(buttons: [ContextMenuEntry] = [], toolsFooter: [NSMenuItem] = []) -> NSMenu {
        let registry = ActionRegistry.standard()
        for id in bound { registry.bind(id) {} }
        return registry.makeBrowserMoreMenu(tabKey: "tab-1", buttons: buttons, chromium: true, toolsFooter: toolsFooter) { _ in
            NSMenuItem(title: "Zoom", action: nil, keyEquivalent: "")
        }
    }

    /// Top level, section by section ("|" a separator), as Atlas lays its menu out.
    private static func outline(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "|" : $0.title }
    }

    @Test func theTopLevelIsShortSectionsOfPlainRows() {
        let menu = Self.menu()
        #expect(Self.outline(menu) == [
            "Zoom", "|",
            "Find in Page", "Print…", "Take Screenshot", "|",
            "History", "Downloads", "Bookmarks", "Passwords", "|",
            "Developer Tools", "Open in Default Browser", "|",
            "Settings…",
        ])
        // Plain rows, as Atlas draws them: no icon column at the top level.
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image == nil })
        // Take Screenshot is the drag-a-section capture; Bookmarks opens Bookmark Manager; Developer Tools toggles DevTools.
        let shot = menu.items.first { $0.title == "Take Screenshot" }
        #expect(shot.flatMap(ActionRegistry.menuRun(of:))?.id == "browserScreenshotSection")
        let bookmarks = menu.items.first { $0.title == "Bookmarks" }
        #expect(bookmarks.flatMap(ActionRegistry.menuRun(of:))?.id == "bookmark.manager")
        let devTools = menu.items.first { $0.title == "Developer Tools" }
        #expect(devTools.flatMap(ActionRegistry.menuRun(of:))?.id == "toggleBrowserDeveloperTools")
    }

    @Test func toolbarButtonsSitInDeveloperSectionWithNoToolsSubmenu() throws {
        let footer = NSMenuItem(title: "Show in Toolbar", action: nil, keyEquivalent: "")
        footer.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        let menu = Self.menu(buttons: [.action("browser.profile.choose")], toolsFooter: [footer])
        let top = Self.outline(menu)
        #expect(!top.contains("Tools"), "the nested Tools junk drawer should be removed")
        #expect(!top.contains("Choose Browser Profile…"), "hidden toolbar buttons are not listed in the More menu")
        let openDefault = try #require(top.firstIndex(of: "Open in Default Browser"))
        #expect(top[openDefault + 1] == "Show in Toolbar")
        #expect(menu.items[openDefault + 1] === footer)
        #expect(footer.image == nil, "dropIcons keeps the Browser More menu text-only")
    }
}
