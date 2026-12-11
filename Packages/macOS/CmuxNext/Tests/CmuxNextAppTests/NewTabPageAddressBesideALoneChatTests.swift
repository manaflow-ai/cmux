import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextLayout
import CmuxNextTabs
import Foundation
import Testing

/// Lucas 2026-12-05: "i open a new tab, and i type an URL/search for something, it opens as a split to my 1st tab
/// (gui)". With an agent chat alone on its screen and a New Tab page beside it in its pane, the page's address took
/// the page's tab, then the chat docked in a new left column, which left the browser in a pane of its own. The
/// rule is a navigation's (Lawrence 2026-11-11) and a lone chat's New Browser Tab's (#49625): the address loads in the
/// page's tab, beside the chat's, and the chat does not dock. Runs the app against a same-tree cmux-tui daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTabPageAddressBesideALoneChatTests {
    @Test(arguments: [AgentPaneOpenTab(kind: .browser, text: "https://example.com/", picked: true),
                      AgentPaneOpenTab(kind: .browser, text: "how do tides work", search: true, picked: true)])
    func anAddressTypedOnAPageBesideALoneChatLoadsInThePagesTab(request: AgentPaneOpenTab) async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let content = try #require(services.windows.active?.workspaceContent)
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let pane = try #require(services.paneController(for: model))
            let terminal = try #require(model.tabs.first?.surface)
            let record = AgentSessionRef(host: AgentSessionRef.host(installID: "cn-lone-chat-page-address"), hostName: "This Mac",
                                         session: "chat-lone-page-address-\(request.search)", harness: "claude")
            let chat = try await connection.request(NewConversationTabRequest(agentSession: record, pane: model.handle))
            try await PinnedPageTests.until({ pane.pane.tabs.contains { $0.surface == chat.surface } })
            try await connection.closeTab(terminal)
            try await PinnedPageTests.until({ pane.pane.tabs.count == 1 && pane.pane.tabs.first?.surface == chat.surface })
            let chatID = try #require(pane.pane.tabs.first?.id)
            PaneHandlers.focus(pane.layoutPaneID, in: content)
            try await PinnedPageTests.until({ content.focusedPane === pane })
            let panes = { store.workspaces.flatMap(\.screens).flatMap(\.panes) }
            let describe = { panes().map { pane in "\(pane.id): [" + pane.tabs.map { "\($0.kind) \($0.id)" }.joined(separator: ", ") + "]" }.joined(separator: "; ") }

            // The person's New Tab page, a tab beside the chat's in the chat's pane.
            pane.newTabPage()
            let shownPage = { () -> String? in
                guard let key = pane.currentTabKey, services.agentTabs.isNewTabPage(key), !ProvisionalTab.isProvisional(key),
                      pane.pane.tabs.contains(where: { $0.id == key }) else { return nil }
                return key
            }
            try await PinnedPageTests.until({ shownPage() != nil }, report: { "no New Tab page beside the chat: \(describe())" })
            let page = try #require(shownPage())
            // The case of the report: a pick on this page docks the chat.
            #expect(NewTabPage.docksChat(pane), "setup: the chat with a page beside it is not a lone chat")

            NewTabPage.replace(page, with: request, cwd: nil, in: pane)
            let browser = { () -> (tab: TabModel, pane: PaneModel)? in
                for pane in panes() { if let tab = pane.tabs.first(where: { $0.kind == .browser && !ProvisionalTab.isProvisional($0.id) }) { return (tab, pane) } }
                return nil
            }
            try await PinnedPageTests.until({ browser() != nil }, report: { "no browser tab: \(describe())" })
            // The dock ran after the browser landed, with the page's close: two frames of the app cover both.
            await NewTabPageAtItsFrameTests.frame(services)
            await NewTabPageAtItsFrameTests.frame(services)
            #expect(browser()?.pane === pane.pane, "the address opened in another pane: \(describe())")
            #expect(panes().first { $0.tabs.contains { $0.id == chatID } } === pane.pane, "the chat left its pane (docked): \(describe())")
            #expect(panes().count == 1, "a pane opened beside the chat: \(describe())")
        }
    }
}
