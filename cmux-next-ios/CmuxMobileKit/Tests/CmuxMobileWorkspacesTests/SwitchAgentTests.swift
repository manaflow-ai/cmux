#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A started chat's message on another agent's model goes on in the same tab, and only ever to the
/// chat the Mac forked: never to the one the tab showed before.
@MainActor
@Suite struct SwitchAgentTests {
    /// A chat bound to one of the Mac's sessions, recording what it is sent.
    final class Bound: AgentSessionSource {
        let summary: AgentSessionSummary
        let boundSessionID: String?
        private(set) var prompts: [String] = []
        init(_ summary: AgentSessionSummary, session: String) {
            self.summary = summary
            boundSessionID = session
        }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {
            if case .prompt(let text, _, _, _, _) = intent { prompts.append(text) }
        }
    }

    @MainActor final class Rig {
        /// The session the phone's list names for the tab.
        var listed = "sess-a"
        var made: [Bound] = []
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let source: WorkspaceTabsSource
        init() {
            let store = AppStore.mock(tabMemory: .inMemory([:]))
            let sessions = AgentSessionDirectory()
            source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", sessions: sessions,
                                         creator: WorkspaceCreator(store: store, backend: backend))
            sessions.makeSource = { [unowned self] summary in
                let chat = Bound(summary, session: listed)
                made.append(chat)
                return chat
            }
        }

        func open() throws -> AgentChatStore {
            try source.chatStore(#require(source.workspaceTab("t-claude")), #require(source.workspace))
        }

        func send() async -> Bool {
            await source.switchAgent("t-claude", to: AgentChatStart(harness: "codex", model: "gpt-6-luna"), request: "r", prompt: "Go on", attachments: [])
        }
    }

    @Test func theMessageGoesToTheForkInTheSameTab() async throws {
        let rig = Rig()
        let before = try rig.open()
        let tabs = rig.source.tabs.map(\.id)
        rig.backend.onSwitched = { _, _, _ in rig.listed = "fork-t-claude" }
        #expect(await rig.send())
        #expect(rig.backend.switched["t-claude"] == AgentChatStart(harness: "codex", model: "gpt-6-luna"))
        #expect(rig.source.tabs.map(\.id) == tabs, "no tab opened")
        #expect(try rig.open() !== before)
        #expect(rig.made.map(\.boundSessionID) == ["sess-a", "fork-t-claude"])
        #expect(rig.made.map(\.prompts) == [[], ["Go on"]])
    }

    /// The phone's list has not moved the tab yet: the message is not sent to the chat it left.
    @Test func aTabStillOnItsOldChatSendsNothing() async throws {
        let rig = Rig()
        _ = try rig.open()
        #expect(await rig.send() == false)
        #expect(rig.made.allSatisfy { $0.prompts.isEmpty })
    }

    @Test func aRefusalShowsTheMacsWordsAndSendsNothing() async throws {
        let rig = Rig()
        let before = try rig.open()
        rig.backend.failNextFork = "Codex isn't signed in."
        #expect(await rig.send() == false)
        #expect(rig.source.toastText == "Codex isn't signed in.")
        #expect(try rig.open() === before)
        #expect(rig.made.allSatisfy { $0.prompts.isEmpty })
    }
}
#endif
