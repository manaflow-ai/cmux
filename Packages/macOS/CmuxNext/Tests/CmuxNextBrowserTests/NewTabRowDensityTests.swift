import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// https://github.com/manaflow-ai/cmux/issues/73119: the New Tab page's omnibar stood a tab strip's height below the
/// tabs, and drew Default's sizes at every density. Its row is now a browser tab's own (``NewTabOmnibarRow``,
/// `navigation: false`): at every density it is exactly as tall as a browser tab's row, its field sits where that row's
/// does, and Compact's row is smaller than Default's. A density change after the row was made resizes it.
@MainActor @Suite(.serialized, .closesItsWindows) struct NewTabRowDensityTests {
    struct Row: Equatable {
        var height: CGFloat
        var toolbar: CGFloat
        var fieldMinY: CGFloat
        var fieldHeight: CGFloat
    }

    static func row(_ chrome: BrowserChromeView) -> Row {
        chrome.density.reapply()
        chrome.layoutSubtreeIfNeeded()
        let field = chrome.addressBar.convert(chrome.addressBar.bounds, to: chrome)
        let top = chrome.isFlipped ? field.minY : chrome.bounds.maxY - field.maxY
        return Row(height: chrome.toolbarRowHeight, toolbar: chrome.toolbarHeight.constant, fieldMinY: top, fieldHeight: field.height)
    }

    static func rows(density: Density) -> (newTab: Row, browser: Row) {
        DesignSettings.shared.density = density
        let (newTab, newTabWindow) = BrowserNavigationRowTests.chrome(navigation: false)
        defer { newTabWindow.close() }
        let (browser, browserWindow) = BrowserNavigationRowTests.chrome(navigation: true)
        defer { browserWindow.close() }
        return (row(newTab), row(browser))
    }

    @Test(arguments: Density.allCases)
    func theNewTabRowIsABrowserTabsRow(density: Density) {
        let saved = DesignSettings.shared.density
        defer { DesignSettings.shared.density = saved }
        let (newTab, browser) = Self.rows(density: density)
        #expect(newTab.height > 0, "setup: the New Tab row shows")
        #expect(newTab == browser, "\(density): the New Tab row is not a browser tab's row")
        #expect(newTab.toolbar == newTab.height, "\(density): the row's toolbar is not its height")
    }

    @Test func compactIsSmallerThanDefault() {
        let saved = DesignSettings.shared.density
        defer { DesignSettings.shared.density = saved }
        let compact = Self.rows(density: .compact).newTab
        let comfortable = Self.rows(density: .comfortable).newTab
        #expect(compact.height < comfortable.height, "Compact's New Tab row is Default's height: \(compact) \(comfortable)")
        #expect(compact.fieldHeight < comfortable.fieldHeight, "Compact's New Tab field is Default's height")
    }

    /// A density change resizes a row that already shows, as on a browser tab.
    @Test func aLiveDensityChangeResizesTheRow() {
        let saved = DesignSettings.shared.density
        defer { DesignSettings.shared.density = saved }
        DesignSettings.shared.density = .comfortable
        let (chrome, window) = BrowserNavigationRowTests.chrome(navigation: false)
        defer { window.close() }
        let before = Self.row(chrome)
        DesignSettings.shared.density = .compact
        let after = Self.row(chrome)
        #expect(after.height < before.height && after.toolbar == after.height, "the row kept Default's height: \(before) \(after)")
        #expect(after == Self.rows(density: .compact).newTab, "the changed row is not a row made at Compact")
    }
}
