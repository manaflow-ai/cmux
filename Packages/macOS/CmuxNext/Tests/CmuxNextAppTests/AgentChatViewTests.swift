import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import Foundation
import Testing

/// View Only: an All chats row's View Only item (`chats.watch`) and `cmux agent view <chat>`
/// (`agentChat.view`) open a Claude Code or Codex chat through the same opener, which asks acpmux
/// to show it without running it (`adopt.watch`, acpmux `hub/watch.rs`).
@MainActor @Suite
struct AgentChatViewTests {
    private static let key = "claude-code:0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
    private static let subject = ChatOpenSubject(title: "Fix the build", harness: "claude-code", sessionID: nil, cwd: "/tmp", key: key)

    @Test func theRowMenuAndTheActionTakeOnlyChatKeys() {
        let request = AgentPaneRequest(body: ["method": "chats.watch", "params": ["key": Self.key]])
        guard case .watchChat(let key) = request else { Issue.record("\(request)"); return }
        #expect(key == Self.key)
        #expect(ChatOpenSubject.isWatchable(key: Self.key))
        #expect(ChatOpenSubject.isWatchable(key: "codex:0199a1b2"))
        for bad in ["", "claude-code:", "opencode:x", "show", "/tmp/x.jsonl", "codex:" + String(repeating: "a", count: 600)] {
            #expect(!ChatOpenSubject.isWatchable(key: bad), "\(bad)")
        }
    }
}
