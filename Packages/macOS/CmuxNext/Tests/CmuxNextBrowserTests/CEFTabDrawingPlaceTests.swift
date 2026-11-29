import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Where Chromium draws a CEF tab's page, as the tab's content view tells the page host (`PageChromiumDrawingPlace`): a
/// cmux page's pane rides a split, close or zoom move only while its page draws in the pane's view tree. With in-tree
/// pages on, every Chromium page read as drawn in a child window, so the New Tab chat zoomed and unzoomed in one frame
/// beside in-tree browser panes that moved (try2 28e6e3ba zoom grid, 2026-11-28).
@MainActor @Suite(.serialized, .closesItsWindows) struct CEFTabDrawingPlaceTests {
    typealias Rig = CEFInTreeFirstLoadFocusTests

    /// In tree: the page draws in the cmux window's own tree, under the move's clip.
    @Test func anInTreeTabsPageDrawsInTheViewTree() throws {
        try Rig.withCmuxWindow { runtime, window, _ in
            let pane = try Rig.pane(runtime, browser: 141, in: window, frame: NSRect(x: 0, y: 0, width: 800, height: 300))
            #expect(!pane.tab.container.drawsPageInOwnWindow,
                    "an in-tree page reads as drawn in a child window: its pane shows a zoom in one frame")
        }
    }

    /// NIGHTLY's child-window mode: the page draws in its own window over the view, which the move's clip does not cut.
    @Test func aChildWindowTabsPageDrawsInItsOwnWindow() throws {
        InTreePages.shared.setForTesting(requested: false)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let (runtime, root) = try FocusSpyShim.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
        let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
        tab.contentView.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        host.add(tab)
        host.ensureCreated(tab)
        let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
        runtime.handle(.afterCreated(browser: 142, request: request, window: 1))
        try #require(tab.presentation == .childWindow, "the tab is not in child-window mode: the test proves nothing")
        #expect(tab.container.drawsPageInOwnWindow,
                "a child-window page reads as drawn in the view tree: its pane rides and the panes under it show through")
    }
}
