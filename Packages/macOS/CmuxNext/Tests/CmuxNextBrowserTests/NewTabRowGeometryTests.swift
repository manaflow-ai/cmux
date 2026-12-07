import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A New Tab page's omnibar row and a browser tab's row are one layout: the row's height, Back, Forward and Reload, the
/// field and the toolbar buttons sit at the same frames, so a switch between a New Tab page and any page moves nothing
/// (Lawrence 2026-12-07: "you see the layout shift as i switch between new tab page and other page? we need to fix").
/// Built the way the app builds them: ``NewTabOmnibarRow`` for the page, ``BrowserChromeView`` for a browser tab.
@MainActor @Suite(.serialized, .closesItsWindows) struct NewTabRowGeometryTests {
    struct Frames: Equatable, CustomStringConvertible {
        var rowHeight: CGFloat
        var navigationShown: Bool
        var back, forward, reload, field: NSRect

        var description: String {
            "row \(rowHeight) nav \(navigationShown) back \(back) forward \(forward) reload \(reload) field.minX \(field.minX) field.maxX \(field.maxX)"
        }
    }

    /// The row's frames in the chrome's toolbar coordinates. The field's trailing edge is left out of the comparison
    /// below: it ends before the page's own badges (a bookmark star on a page that can be bookmarked).
    static func frames(_ chrome: BrowserChromeView) -> Frames {
        chrome.layoutSubtreeIfNeeded()
        func inRow(_ view: NSView) -> NSRect { view.isHiddenOrHasHiddenAncestor ? .zero : view.convert(view.bounds, to: chrome.toolbar) }
        return Frames(rowHeight: chrome.toolbarRowHeight, navigationShown: !chrome.navigationGroup.isHidden,
                      back: inRow(chrome.backButton), forward: inRow(chrome.forwardButton), reload: inRow(chrome.reloadButton),
                      field: inRow(chrome.addressBar))
    }

    static func newTabRow() -> NewTabOmnibarRow {
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        return NewTabOmnibarRow(key: "ntp", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
    }

    static func browserChrome() -> BrowserChromeView {
        let tab = MockBrowserEngine(kind: .webkit).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com")))
        return BrowserChromeView(tab: tab)
    }

    /// The New Tab page's row rests where a browser tab's does, in both address bar layouts: Back, Forward and Reload at
    /// the same frames and the field starting at the same x. The row had no navigation group from 041fa2482071 (#75189)
    /// until #76546, so its field started about 60 pt to the left and every switch slid the field and faded the buttons.
    @Test(arguments: [OmnibarPlacement.separate, .compact])
    func aNewTabPageRowRestsAsABrowserTabRow(layout: OmnibarPlacement) {
        DesignSettings.shared.browserAddressBarLayout = layout
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        let row = Self.newTabRow()
        let rowWindow = ToolbarButtonsStateTests.window(row)
        defer { rowWindow.close() }
        let browser = Self.browserChrome()
        let browserWindow = ToolbarButtonsStateTests.window(browser)
        defer { browserWindow.close() }

        let page = Self.frames(row.chrome), tab = Self.frames(browser)
        #expect(page.rowHeight == tab.rowHeight, "one row height: \(page) vs \(tab)")
        #expect(page.navigationShown && tab.navigationShown, "Back, Forward and Reload on both rows: \(page) vs \(tab)")
        #expect(page.back == tab.back && page.forward == tab.forward && page.reload == tab.reload, "the buttons at one place: \(page) vs \(tab)")
        #expect(page.field.minX == tab.field.minX && page.field.minY == tab.field.minY && page.field.height == tab.field.height,
                "the field starts at one place: \(page) vs \(tab)")
    }

    /// The page has no history: Back and Forward show disabled, as on a browser tab that has not navigated.
    @Test func aNewTabPageHasNoHistoryToGoTo() {
        let row = Self.newTabRow()
        let window = ToolbarButtonsStateTests.window(row)
        defer { window.close() }
        row.chrome.layoutSubtreeIfNeeded()
        #expect(!row.chrome.backButton.isEnabled && !row.chrome.forwardButton.isEnabled)
    }
}
