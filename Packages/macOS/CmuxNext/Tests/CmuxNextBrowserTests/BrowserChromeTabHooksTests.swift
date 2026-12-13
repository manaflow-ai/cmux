import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// One chrome per pane (#32909 step B): the host writes each tab's hooks and per-tab presentation to the tab's
/// `BrowserChromeTabState`, never to a chrome it does not show. The chrome that shows the tab runs that tab's
/// hooks only, and what a hidden tab was given (a notice, its bookmarks bar, its star) shows when it shows.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserChromeTabHooksTests {
    static func tab(_ host: String) -> MockBrowserTab {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://\(host)/")))
        tab.load(URL(string: "https://\(host)/")!)
        return tab
    }

    /// A window showing `content`: a chrome, or a pane's content host that holds one.
    static func shown(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        content.frame = window.contentLayoutRect
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        return window
    }

    @Test func theShownChromeRunsTheShownTabsHooksOnly() {
        let a = Self.tab("a.example"), b = Self.tab("b.example")
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()
        var overrides: [String] = []
        stateA.loadOverride = { _ in overrides.append("a"); return true }
        stateB.loadOverride = { _ in overrides.append("b"); return true }
        stateA.tabKey = "tab-a"
        stateB.tabKey = "tab-b"
        let chrome = BrowserChromeView(tab: a)
        let window = Self.shown(chrome)
        defer {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
        chrome.bind(a, state: stateA)
        _ = chrome.loadOverride?(URL(string: "https://x.example/")!)
        chrome.bind(b, state: stateB)
        _ = chrome.loadOverride?(URL(string: "https://x.example/")!)
        #expect(overrides == ["a", "b"])
        #expect(chrome.addressBar.tabKey == "tab-b")
        #expect(stateA.chrome == nil && stateB.chrome === chrome, "only the shown tab's state names the chrome")
    }

    @Test func aHiddenTabsNoticeStarAndBarShowWhenItShows() {
        let a = Self.tab("a.example"), b = Self.tab("b.example")
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()
        let chrome = BrowserChromeView(tab: a)
        let window = Self.shown(chrome)
        defer {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
        chrome.bind(a, state: stateA)
        let bar = NSView()
        stateB.showNotice("for b")
        stateB.bookmarkStar = .on
        stateB.accessory = (bar, 28)
        #expect(chrome.noticeText == nil, "a hidden tab's notice does not show on the tab that shows")
        #expect(chrome.accessoryView == nil)
        chrome.bind(b, state: stateB)
        #expect(chrome.noticeText == "for b")
        #expect(chrome.addressBar.bookmarkStarState == .on)
        #expect(chrome.accessoryView === bar)
        chrome.bind(a, state: stateA)
        #expect(chrome.noticeText == nil && chrome.accessoryView == nil, "tab A shows none of B's")
        #expect(stateB.noticeText == "for b", "B's notice waits for B")
    }

    /// Field log, 2026-12-02: a copy whose Chromium could not start showed its notice on one restored Chromium pane
    /// only. Idle hibernation tore the others' panes down (`PaneController.teardown` drops the pane's chrome); the
    /// rebuilt panes bound the same waiting tabs with no notice, so they stayed blank with no word why. The tab keeps
    /// its notice: each chrome that binds it shows it, until the person closes it.
    @Test func aTabsNoticeOutlivesItsPanesChromeUntilThePersonClosesIt() throws {
        let page = Self.tab("x.example")
        let state = BrowserChromeTabState()
        state.showNotice("waits", untilResolved: true)
        // The pane's content host holds the chrome, as `PaneController` does; the pane holds the only `BrowserPaneChrome`.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let window = Self.shown(host)
        defer {
            window.close()
            page.close()
        }
        weak var dropped: BrowserChromeView?
        autoreleasepool {
            let first = BrowserPaneChrome()
            let chrome = first.bind(page, state: state)
            host.addSubview(chrome)
            #expect(chrome.noticeText == "waits")
            dropped = chrome
            first.drop()  // the workspace hibernates: `PaneController.teardown` drops the pane's chrome
        }
        #expect(dropped == nil && state.chrome == nil, "the torn-down pane's chrome is gone, as in the app")
        let rebuilt = BrowserPaneChrome()
        let chrome = rebuilt.bind(page, state: state)
        host.addSubview(chrome)
        #expect(chrome.noticeText == "waits", "the rebuilt pane says why its page waits")
        try #require(chrome.currentNotice).onClose?()  // the person closes it
        rebuilt.drop()
        let again = BrowserPaneChrome().bind(page, state: state)
        host.addSubview(again)
        #expect(again.noticeText == nil, "a notice the person closed stays closed")
        #expect(state.noticeText == nil)
    }
}
