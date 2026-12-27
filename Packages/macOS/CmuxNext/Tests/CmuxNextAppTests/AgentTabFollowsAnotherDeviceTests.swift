import AppKit
@testable import CmuxNextApp
@testable import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextDaemon
import Foundation
import Testing

/// A phone that continues a chat on another agent's model moves the tab to the fork
/// (`bind-conversation-tab-session`), against a real cmux-tui daemon. A page open here on the chat
/// the tab left kept showing and sending to it, and its next attach moved the tab back.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct AgentTabFollowsAnotherDeviceTests {
    @Test func anOpenPageFollowsTheChatAPhoneMovesItsTabTo() async throws {
        let launched = try await RapidWorkspaceCreateTests.launch()
        let services = launched.services
        let tabs = services.agentTabs
        tabs.localHost = tabs.localHost ?? AgentSessionRef.host(installID: "follow-test")
        tabs.holdsTabs = { _ in true }
        let store = services.daemon.store
        let key = WorkspaceKey.generate()
        func tab() -> TabModel? { store.workspaces.first { $0.key == key }?.screens.flatMap(\.panes).flatMap(\.tabs).first }

        let result: Result<Void, any Error>
        do {
            try #require(tabs.canHostChat, "this build has no agent page")
            let work = try AgentSessionWorkspace.open(session: "chat-a", name: "lane", key: key, cwd: nil, focus: true, services: services)
            _ = await work.value
            _ = await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { tab().map { !ProvisionalTab.isProvisional(surface: $0.surface) } ?? false }
            let listed = try #require(tab())
            let view = try #require(tabs.view(for: listed.id))
            try #require(view.model.sessionId == "chat-a")
            let connection = try #require(services.daemon.connection)

            // The phone's switch.
            _ = try await connection.request(BindConversationTabSessionRequest(surface: listed.surface, session: "chat-b", expectedSession: "chat-a"))
            let followed = await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { view.model.sessionId == "chat-b" }
            #expect(followed, "the page still shows \(view.model.sessionId ?? "none")")
            #expect(tabs.view(for: listed.id) === view, "the page switches in place")

            // acpmux names the left chat's agent late: the tab stays on the fork.
            #expect(view.model.tabFollower.moved(from: "chat-a") && !view.model.tabFollower.moved(from: "chat-b"), "a late reply for the left chat would take the tab back")
            #expect(tab()?.agentSession?.session == "chat-b")
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await launched.stop()
        try result.get()
    }
}
