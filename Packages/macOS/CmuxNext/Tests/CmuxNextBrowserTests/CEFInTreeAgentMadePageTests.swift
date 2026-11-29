import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// In tree, the agent-made page of `CEFDeferredTabShowTests.aPageAnAgentMakesInTheTurnItShowsIsShownAndPlacedAsOneMadeAfterTheFrame`:
/// a pane shows a new page in this turn, and an agent's command on it lands in the same turn (a page `rebuildStale` put
/// in place of a stale one, driven again at once). The command makes the browser there (`AppBrowserPage.ensureBrowser`,
/// `CEFAgentRelay.createBrowser`), before the creation after the frame (`CEFPaneHost.createDeferred`), which then finds
/// the browser made. That creation was the only one that showed a page joining its pane's live window, and it skipped
/// the show for a page made meanwhile: the in-tree hosting (`CEFInTreeHosting.pageShown`) kept naming the pane's old
/// page, whose view Chromium had just taken out of the container. Child-window mode lost the keyboard that way (other-Mac
/// runs ofe-before3-side page 3 and cmux17's ofe-hidden4-after page 3).
///
/// The stand-in Chromium window of ``CEFInTreeJoiningTabFocusTests`` (each tab's WebContentsViewCocoa, the active
/// tab's in cmux's container) and its cmux window, which judges each keyboard move with the in-tree gate.
extension CEFInTreeJoiningTabFocusTests {
    @Test func aPageAnAgentMakesInTheTurnItShowsIsShownInTreeAndTakesTheKeyboard() throws {
        try Self.withCmuxWindow { runtime, window, _ in
            let frame = NSRect(x: 0, y: 0, width: 800, height: 300)
            let chromium = StandInChromiumWindow(first: Self.firstBrowser)
            JoiningTabShim.onTabAdd = { activate in
                MainActor.assumeIsolated { chromium.tabAdd(Self.joiningBrowser, activate: activate, runtime: runtime) }
            }
            JoiningTabShim.onGrant = { browser in
                MainActor.assumeIsolated { _ = Self.chromiumAsksForFocus(browser, .system, runtime, chromium) }
            }
            let root = try #require(window.contentView)
            let host = CEFPaneHost(key: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default), runtime: runtime)
            let first = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            first.contentView.frame = frame
            host.add(first)
            host.ensureCreated(first)
            let request = try #require(runtime.pendingWindows.first { $0.value === host }?.key)
            runtime.handle(.afterCreated(browser: Self.firstBrowser, request: request, window: 1))
            root.addSubview(first.contentView)
            #expect(host.hostView.inTree.pageWindowCreated(browser: Self.firstBrowser, calls: chromium.calls))
            CEFInTreeFirstLoadFocusTests.endTurn()
            let firstView = try #require(chromium.navigationMakesItsView(Self.firstBrowser))
            first.setFocused(true)
            try #require(window.firstResponder === firstView,
                         "the pane's first page did not take the keyboard: the test proves nothing (\(first.focusAskState))")

            // The pane shows a new page in the first page's place, and the focus model asks for it.
            let page = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            page.contentView.frame = frame
            host.add(page)
            page.load(try #require(URL(string: Self.address)))
            root.addSubview(page.contentView)
            first.contentView.removeFromSuperview()
            page.setFocused(true)
            try #require(page.browserID == nil && page.pendingFocus, "the page had a browser or kept no ask: \(page.focusAskState)")

            // An agent's command on the page in the same turn makes its browser, before the creation after the frame.
            page.agentRelay.createBrowser()
            try #require(page.browserID == Self.joiningBrowser && chromium.pages[Self.joiningBrowser]?.contents.superview != nil,
                         "the agent's command did not join the pane's live window as its shown tab: the test proves nothing")
            CEFInTreeFirstLoadFocusTests.endTurn() // the creation after the frame finds the browser made

            let container = try #require(host.hostView.inTree.container)
            #expect(host.hostView.inTree.browser == Self.joiningBrowser,
                    "the in-tree hosting still names the pane's old page (browser \(String(describing: host.hostView.inTree.browser))): the agent-made page was never shown in tree")
            #expect(host.hostView.inTree.page === chromium.pages[Self.joiningBrowser]?.contents
                        && chromium.pages[Self.joiningBrowser]?.contents.superview === container,
                    "the in-tree hosting holds a view Chromium took out of the container, not the shown page's")

            // The navigation makes the page's view; Chromium's restore and CEF's ask after it; the first load ends. A key
            // typed now goes to the window's first responder.
            let view = try #require(chromium.navigationMakesItsView(Self.joiningBrowser))
            chromium.focus(Self.joiningBrowser)
            Self.chromiumAsksForFocus(Self.joiningBrowser, .navigation, runtime, chromium)
            CEFDeferredFocusTests.load(runtime, Self.joiningBrowser, Self.address)
            #expect(window.firstResponder === view,
                    "a key typed now reaches no page: first responder \(String(describing: window.firstResponder)), \(page.focusAskState)")
            _ = firstView
        }
    }
}
