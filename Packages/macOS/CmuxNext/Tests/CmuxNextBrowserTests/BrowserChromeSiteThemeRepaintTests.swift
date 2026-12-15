import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite(.serialized) struct BrowserChromeSiteThemeRepaintTests {
    /// Repeated `BrowserChromeView.render()` passes during navigation (progress, title,
    /// history, URL updates) must not re-run full toolbar surface/divider/button/ink repaints
    /// when the site chrome inputs have not changed.
    @Test func unchangedNavigationRendersSkipRedundantSurfaceRepaints() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let chrome = BrowserChromeView(tab: tab, design: DesignSettings())
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        let baselineRepaints = chrome.siteChrome.surfaceRepaints
        #expect(baselineRepaints >= 1, "initial attach paints toolbar surfaces once")

        // Drive 30 renders (title, progress, history, same-origin URL updates).
        for step in 1...10 {
            tab.simulate(.progress(0.1 + 0.08 * Double(step)))
            tab.simulate(.titleChanged("Loading \(step)"))
            tab.simulate(.historyChanged(canGoBack: step.isMultiple(of: 2), canGoForward: false))
            chrome.render()
        }
        await NewTabQuietLoadTests.rendered()

        #expect(chrome.siteChrome.surfaceRepaints == baselineRepaints,
                "unchanged toolbar surfaces must not repaint on every chrome render")
    }

    /// Changing navigation visibility or theme/appearance invalidates the surface cache and repaints.
    @Test func layoutAndAppearanceChangesTriggerRepaint() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let chrome = BrowserChromeView(tab: tab, design: DesignSettings())
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        let before = chrome.siteChrome.surfaceRepaints
        chrome.setShowsNavigation(false, animated: false)
        chrome.syncToolbarChromeTheme(animated: false)
        #expect(chrome.siteChrome.surfaceRepaints == before + 1, "navigation visibility change must repaint")

        let afterNav = chrome.siteChrome.surfaceRepaints
        chrome.updateColors()
        #expect(chrome.siteChrome.surfaceRepaints == afterNav + 1, "explicit updateColors() must repaint")
    }
}
