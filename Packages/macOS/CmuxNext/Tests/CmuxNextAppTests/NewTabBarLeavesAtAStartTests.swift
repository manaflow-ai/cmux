import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import Testing

/// Lucas 2026-12-05: "we need to make sure we hide the omnibar as soon as a prompt is sent". A prompt sent from a New
/// Tab page draws the chat at once, but the pane became a chat only when the chat's session came
/// (`chat.persistSession`), seconds later on a cold start: until then the New Tab page's omnibar row
/// (``AgentPaneTopBar``) stayed over the chat. The page now reports the view it draws (`newTab.viewShown`), and the
/// bar follows it.
@MainActor @Suite struct NewTabBarLeavesAtAStartTests {
    /// A New Tab page with its bar, 34 points high, laid out in a 600 by 400 pane.
    static func page() throws -> (view: AgentPaneView, bar: NSView) {
        let view = try NewTabBarTabRowTests.page(newTab: true)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let bar = NSView()
        view.topBar.set(bar) { 34 }
        view.layoutSubtreeIfNeeded()
        try #require(view.showsToolbarRow && !bar.isHidden, "setup: a New Tab page shows its bar")
        try #require(view.topBar.contentFrame(in: view.bounds).height == 366, "setup: the page lies under its bar")
        return (view, bar)
    }

    @Test func theBarLeavesWhenAStartLeavesTheNewTabView() async throws {
        let (view, bar) = try Self.page()
        _ = await view.model.respond(to: .newTabViewShown(false))
        view.layoutSubtreeIfNeeded()
        #expect(view.model.newTab != nil, "setup: the chat has no session yet, the pane is still a New Tab page")
        #expect(!view.showsToolbarRow, "the omnibar row stayed over the chat the start drew")
        #expect(bar.isHidden)
        #expect(view.topBar.contentFrame(in: view.bounds) == view.bounds, "the chat did not get the bar's room")
        #expect(view.tabRowToolsWidth ?? 0 > 0, "the chat's header tools stayed out of the tab row")
    }

    @Test func theBarReturnsWithThePageOfAFailedStart() async throws {
        let (view, bar) = try Self.page()
        _ = await view.model.respond(to: .newTabViewShown(false))
        _ = await view.model.respond(to: .newTabViewShown(true))
        view.layoutSubtreeIfNeeded()
        #expect(view.showsToolbarRow && !bar.isHidden, "the New Tab page came back without its omnibar row")
        #expect(view.topBar.contentFrame(in: view.bounds).height == 366)
    }

    /// A page that loads again (a reload, a crash retry) mounts on its New Tab view and reports nothing.
    @Test func aPageThatLoadedAgainShowsItsBar() async throws {
        let (view, bar) = try Self.page()
        _ = await view.model.respond(to: .newTabViewShown(false))
        view.pageLoadedAgain()
        view.layoutSubtreeIfNeeded()
        #expect(view.showsToolbarRow && !bar.isHidden, "the reloaded New Tab page lost its omnibar row")
    }

    /// A page that stays sends `ready` again (Retry on a host error, a refused reconnect): it still draws the chat, and
    /// reports nothing, so the row stays away.
    @Test func aHandshakeOfThePageThatStaysKeepsTheBarAway() async throws {
        let (view, bar) = try Self.page()
        _ = await view.model.respond(to: .newTabViewShown(false))
        _ = await view.model.respond(to: .ready)
        view.layoutSubtreeIfNeeded()
        #expect(!view.showsToolbarRow && bar.isHidden, "a second handshake put the omnibar row back over the chat")
    }

    /// The session came: the pane is a chat. A report after that is about no New Tab page, and the next New Tab page
    /// of this pane starts with its bar.
    @Test func aChatKeepsNoMarkOfTheView() async throws {
        let (view, bar) = try Self.page()
        _ = await view.model.respond(to: .newTabViewShown(false))
        _ = await view.model.respond(to: .persistSession("s1"))
        try #require(view.model.newTab == nil, "setup: the pane became a chat")
        #expect(!view.model.newTabViewLeft)
        _ = await view.model.respond(to: .newTabViewShown(false))
        #expect(!view.model.newTabViewLeft, "a chat's report marked the pane's next New Tab page")
        _ = await view.model.respond(to: .newTabViewShown(true))
        view.layoutSubtreeIfNeeded()
        #expect(!view.showsToolbarRow && bar.isHidden, "a chat got the New Tab page's omnibar row")
    }

    /// The report is the page's own, not the person's input: a page it came from is still an untouched one.
    @Test func theReportIsNoTouch() async throws {
        let (view, _) = try Self.page()
        let touched = view.model.userTouched
        _ = await view.model.respond(to: .newTabViewShown(false))
        #expect(view.model.userTouched == touched)
    }
}
