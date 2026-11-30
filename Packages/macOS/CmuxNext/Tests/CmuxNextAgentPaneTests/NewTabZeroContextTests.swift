import AppKit
@testable import CmuxNextAgentPane
import Testing

/// Leo, ask-acaf57cddd (2026-11-27): "for some reason the new tab page is sometimes opening as just [a screenshot of
/// the empty chat] idk some agent chat view?". The fix at the source (shadow-leo): "a new tab shouldn't be reading
/// agent-chat state at all, so make it take no inherited context and let the chat view be opt-in". A New Tab tab
/// adopts a page view (the spare, or the untouched page of another New Tab tab: `AgentTabStore.adoptSpare(_:key:page:)`);
/// the view is that tab's New Tab page with the tab's context and nothing else. There is no refused-context path:
/// only a chat-less view is ever handed one (``AgentPaneView/isUntouchedNewTab``).
@MainActor @Suite
struct NewTabZeroContextTests {
    struct Host: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { .mock }
    }

    @Test func aPageWithNoChatBecomesTheTabsNewTabPage() throws {
        let model = AgentPaneModel(host: Host())
        try #require(model.newTab == nil && model.sessionId == nil, "setup: the page is a plain chat page with no chat")
        let page = AgentPaneNewTab(kind: .agent, cwd: "/tabs/project")
        model.adoptNewTab(page)
        #expect(model.newTab == page, "a New Tab tab's context was ignored by a page with no chat: the tab draws a bare chat")
        #expect(model.newTabForPage != nil, "the page gets no New Tab context to draw")
    }

    /// A chat keeps its chat because nothing picks its view for a New Tab tab, not because the model refuses one.
    @Test func aPageWithAChatIsNeverAnUntouchedNewTabPage() throws {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: Host(), sessionId: "chat-1", newTab: AgentPaneNewTab(kind: .agent))
        #expect(model.newTab == nil, "a chat's model was made as a New Tab page")
        let view = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null"))), "setup: no page view")
        #expect(!view.isUntouchedNewTab, "a chat's view is offered to a New Tab tab (idlePage, the spare pool)")
    }

    @Test func aNewTabPageTakesTheNextTabsContext() {
        let model = AgentPaneModel(host: Host(), newTab: AgentPaneNewTab(kind: .agent))
        let page = AgentPaneNewTab(kind: .agent, cwd: "/next/tab")
        model.adoptNewTab(page)
        #expect(model.newTab == page)
    }

    /// newTab never reads agent-chat state: what the page is sent is the tab's context as given, plus the start folder.
    /// A chat's typed text, the window's new-chat leftover (cmux#32276) and the chat the view showed before stay out.
    @Test func newTabNeverReadsAgentChatState() {
        // The view was a chat's before (a session bound and gone): nothing of it reaches the next page.
        let model = AgentPaneModel(host: Host(), seed: AgentPaneSeedSource(AgentPaneSeed(cwd: "/the/chats/folder", draft: "typed in the chat this view was")))
        let page = AgentPaneNewTab(kind: .agent, cwd: "/tabs/project")
        model.adoptNewTab(page)
        var sent = model.newTabForPage
        #expect(sent?.draft == nil, "the New Tab page got a draft from agent-chat state")
        sent?.start = page.start
        #expect(sent == page, "the New Tab page got context the tab did not give it")
    }
}
