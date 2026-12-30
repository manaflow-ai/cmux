import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows) struct BrowserToolbarZoneDividersFastPathTests {
    @Test func zoneDividersCachePaintKeyAndRefreshOnAppearanceChange() {
        let engine = MockBrowserEngine()
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let chrome = BrowserChromeView(tab: tab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        chrome.frame = window.contentView!.bounds
        window.contentView!.addSubview(chrome)
        chrome.layoutSubtreeIfNeeded()

        let dividers = BrowserToolbarZoneDividers()
        dividers.install(in: chrome)
        let aquaPaint = dividers.appliedPaintKey
        #expect(aquaPaint != nil)

        // Steady-state refresh retains the cached paint key.
        dividers.refresh(for: chrome)
        #expect(dividers.appliedPaintKey == aquaPaint)

        // Appearance change updates divider colors.
        window.appearance = NSAppearance(named: .darkAqua)
        chrome.appearance = NSAppearance(named: .darkAqua)
        chrome.toolbar.appearance = NSAppearance(named: .darkAqua)
        dividers.refresh(for: chrome)
        #expect(dividers.appliedPaintKey != nil)
        #expect(dividers.appliedPaintKey != aquaPaint)
    }
}
