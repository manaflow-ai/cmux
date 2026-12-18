import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextTabs
import Foundation
import Testing

/// A browser's view answers its pane's paint hold (`BrowserMovedPageWaiting`: a web tab whose page changed Chromium
/// window waits for its first frame there). A workspace's first-frame rule therefore compares its size with the size
/// its pane expects, as it does a chat's or a terminal's (`WorkspaceFirstFrame.hasChildMismatchOrPendingReveal`).
/// With the address field in the tab row the shown view lies under the row, over the whole pane, and the expected
/// size left that out (`paneFillsPaneForReveal`): every switch to a workspace that shows a web tab that way beside a
/// drawn chat or terminal would have kept the old workspace for a layout pass.
@MainActor @Suite(.serialized) struct WebTabRevealSizeTests {
    /// A pane at rest that shows a web tab reports no size mismatch, with the field in the tab row or in its own row
    /// and the toolbar at the top or at the bottom. Counted: the mismatches of the four.
    @Test func aPaneAtRestShowingAWebTabHasTheSizeItsWorkspaceExpects() throws {
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        var mismatches: [String] = []
        for layout in [OmnibarPlacement.compact, .separate] {
            for toolbar in [ToolbarPosition.top, .bottom] {
                DesignSettings.shared.browserAddressBarLayout = layout
                let browser = BrowserChromeView(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com"))))
                let tabs = [TabItem(id: TabID("page"), title: "Example"), TabItem(id: TabID("other"), title: "Other")]
                let pane = PaneContentView(stripModel: TabStripModel(tabs: tabs), reveal: LaunchReveal(deadline: .zero))
                pane.toolbarPosition = toolbar
                pane.frame = NSRect(x: 0, y: 0, width: 1200, height: 500)
                let workspace = NSView(frame: pane.frame)
                workspace.addSubview(pane)

                pane.show(browser)
                pane.needsLayout = true
                pane.layoutSubtreeIfNeeded()
                if layout == .compact, toolbar == .top {
                    try #require(BrowserTabRowField.isInTabRow(browser.addressBar), "the browser's field sits in the tab row")
                }
                if WorkspaceFirstFrame(of: workspace).hasChildMismatchOrPendingReveal(targetSize: workspace.bounds.size) {
                    mismatches.append("\(layout.rawValue), toolbar \(toolbar.rawValue): the browser is \(browser.frame.size), its pane expects \(String(describing: pane.expectedContentSizeForReveal))")
                }
            }
        }
        #expect(mismatches.isEmpty, "a pane at rest that shows a web tab reports a size mismatch: \(mismatches)")
    }
}
