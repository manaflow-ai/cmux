import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// The New Tab page's bar is the browser tab's bar (⌘⇧L) to the pixel: one ``BrowserChromeView``, with Back, Forward and
/// Reload. #73562 built it as a row without them (`navigation: false`), so the page's bar had no arrows and moved its
/// field to the toolbar's inset (2026-12-04: "add back the arrows and make it completely match the cmd shift L browser
/// omnibar"). Both rows rest at the same frames, so a pane going between them shows one bar that stays put.
@MainActor @Suite(.serialized, .closesItsWindows) struct NewTabOmnibarRowNavigationTests {
    static func newTabRow() -> NewTabOmnibarRow {
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        return NewTabOmnibarRow(key: "new-tab", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() },
                                history: nil, actions: actions)
    }

    /// A ⌘⇧L browser tab's chrome: a fresh tab, no history, no extensions.
    static func browserChrome() -> BrowserChromeView {
        let tab = MockBrowserEngine(kind: .webkit).makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let chrome = BrowserChromeView(tab: tab)
        chrome.bind(tab, state: BrowserEntry(tab: tab).state)
        return chrome
    }

    static func shown(_ view: NSView) -> Bool {
        sequence(first: view, next: { $0.superview }).allSatisfy { !$0.isHidden && $0.alphaValue > 0 }
    }

    @Test func theNewTabRowShowsBackForwardAndReload() {
        let row = Self.newTabRow()
        let window = ToolbarButtonsStateTests.window(row)
        defer { window.close() }
        row.layoutSubtreeIfNeeded()
        let chrome = row.chrome
        for button in [chrome.backButton, chrome.forwardButton, chrome.reloadButton] {
            #expect(button.window === window && Self.shown(button), "\(button.accessibilityLabel() ?? "button") shows")
            #expect(button.frame.width > 0 && button.frame.maxX <= chrome.addressBar.frame.minX, "before the field")
        }
        #expect(!chrome.backButton.isEnabled && !chrome.forwardButton.isEnabled, "the page has no history")
        #expect(chrome.reloadButton.isEnabled)
    }

    /// The New Tab row and a browser tab's row lay out the same: the buttons and the field at the same frames.
    @Test func theNewTabRowMatchesABrowserTabsRow() {
        let row = Self.newTabRow()
        let rowWindow = ToolbarButtonsStateTests.window(row)
        defer { rowWindow.close() }
        let browser = Self.browserChrome()
        let browserWindow = ToolbarButtonsStateTests.window(browser)
        defer { browserWindow.close() }
        row.layoutSubtreeIfNeeded()
        browser.layoutSubtreeIfNeeded()
        let newTab = row.chrome
        func frame(_ view: NSView, in chrome: BrowserChromeView) -> NSRect { view.convert(view.bounds, to: chrome.toolbar) }
        #expect(frame(newTab.addressBar, in: newTab) == frame(browser.addressBar, in: browser))
        #expect(frame(newTab.backButton, in: newTab) == frame(browser.backButton, in: browser))
        #expect(frame(newTab.forwardButton, in: newTab) == frame(browser.forwardButton, in: browser))
        #expect(frame(newTab.reloadButton, in: newTab) == frame(browser.reloadButton, in: browser))
        #expect(newTab.toolbarRowHeight == browser.toolbarRowHeight)
    }
}
