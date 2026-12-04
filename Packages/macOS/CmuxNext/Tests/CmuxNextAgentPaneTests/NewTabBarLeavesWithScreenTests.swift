import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// cmux#74085: a chat sent from a New Tab page kept the New Tab's omnibar row under the tab strip. The row showed while
/// the model had a New Tab (``AgentPaneModel/newTab``), which only the chat's session clears, and a Cloud start or a
/// slow harness answers with that session long after the page drew the chat. The page now says when it leaves its New
/// Tab screen (`newTab.shown`), and the row goes with it, page laid out over the whole pane.
@MainActor @Suite struct NewTabBarLeavesWithScreenTests {
    struct Host: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { .mock }
    }

    static let barHeight: CGFloat = 34

    /// A New Tab page with the App's omnibar row over it, laid out at 800 x 600.
    static func newTabPage() throws -> (view: AgentPaneView, bar: NSView) {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: Host(), newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null"))), "setup: no page view")
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let bar = NSView()
        view.topBar.set(bar) { barHeight }
        view.layoutSubtreeIfNeeded()
        return (view, bar)
    }

    static func report(_ shown: Bool, to view: AgentPaneView) async {
        let request = AgentPaneRequest(body: ["method": "newTab.shown", "params": ["shown": shown]])
        #expect(request == .newTabShown(shown))
        #expect(await view.model.respond(to: request)["ok"] as? Bool == true)
    }

    @Test func theRowLeavesWhenThePageLeavesItsNewTabScreen() async throws {
        let (view, bar) = try Self.newTabPage()
        try #require(view.showsToolbarRow && !bar.isHidden, "setup: the New Tab page shows its row")
        try #require(view.topBar.contentFrame(in: view.bounds).height == 600 - Self.barHeight, "setup: the page sits under the row")

        // Send: the page draws the chat now; its session comes later (a Cloud start, Antigravity's session/new).
        await Self.report(false, to: view)
        #expect(view.model.newTab != nil, "setup: no session yet, the model still holds the New Tab")
        #expect(!view.showsToolbarRow, "the New Tab's omnibar row stayed over the chat the page drew")
        #expect(bar.isHidden)
        #expect(view.topBar.contentFrame(in: view.bounds) == view.bounds, "the chat kept a band where the row was")

        // The session arrives: still no row.
        _ = await view.model.respond(to: .persistSession("s1"))
        #expect(!view.showsToolbarRow)
        #expect(bar.isHidden)
    }

    /// A start that fails before any chat opens gives the page back its New Tab screen (App.tsx `returnToNewTab`):
    /// the row comes back with it, and that report is no use of the page (it can still go back to the spare pool).
    @Test func theRowComesBackWithTheNewTabScreen() async throws {
        let (view, bar) = try Self.newTabPage()
        await Self.report(false, to: view)
        try #require(!view.showsToolbarRow)
        await Self.report(true, to: view)
        #expect(view.showsToolbarRow, "a failed start's New Tab page came back without its omnibar row")
        #expect(!bar.isHidden)
        #expect(view.topBar.contentFrame(in: view.bounds).height == 600 - Self.barHeight)

        let (fresh, _) = try Self.newTabPage()
        await Self.report(true, to: fresh)
        #expect(!fresh.model.userTouched, "a page saying it shows its New Tab screen was taken out of the spare pool")
    }

    /// A new document starts on the New Tab screen, whatever the last one said (``AgentPaneModel/newTabDocumentLoaded()``).
    @Test func aNewDocumentShowsTheRowAgain() async throws {
        let (view, bar) = try Self.newTabPage()
        await Self.report(false, to: view)
        view.model.newTabDocumentLoaded()
        #expect(view.showsToolbarRow)
        #expect(!bar.isHidden)
    }

    @Test func aReportWithoutAFlagIsRefused() {
        #expect(AgentPaneRequest(body: ["method": "newTab.shown"]) == .unsupported("newTab.shown"))
        #expect(AgentPaneRequest(body: ["method": "newTab.shown", "params": ["shown": "no"]]) == .unsupported("newTab.shown"))
    }
}
