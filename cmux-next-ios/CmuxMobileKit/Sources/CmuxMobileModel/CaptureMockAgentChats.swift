#if DEBUG
import Foundation

// Capture vehicle only (never merge): mock mode lists agent chats, so Search Agent Chats shows in a
// workspace's page menu and the Chats list can be captured on every ref the same way.
// `CMUX_CAPTURE_AGENT_CHATS=0`: no chats (the empty state).
extension MockWorkspaceCreationBackend: AgentChatsBackend {
    public func canListAgentChats(on macID: String) -> Bool { true }

    public func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        try? await Task.sleep(for: .milliseconds(300))
        if ProcessInfo.processInfo.environment["CMUX_CAPTURE_AGENT_CHATS"] == "0" {
            return AgentChatPage(chats: [], nextCursor: nil)
        }
        let start = cursor.flatMap(Int.init) ?? 0
        let harnesses = ["claude", "codex", "claude", "codex", "claude"]
        let statuses = ["idle", "running", "waiting", "idle", "idle", "idle"]
        let titles = ["Fix the flaky upload test", "Port the sidebar to Rust", "Review the Cloud billing PR",
                      "Draft release notes", "Profile the terminal flood", "Bump the Ghostty submodule",
                      "Triage crash reports", "Write the onboarding copy"]
        // Ages relative to now, so every run shows the same "N hr. ago".
        let now = Date()
        let chats = (start..<(start + 20)).map { n in
            AgentChatListing(id: "capture-chat-\(n)", title: "\(titles[n % titles.count]) \(n)", harness: harnesses[n % harnesses.count],
                             cwd: "/Users/aziz/Development/cmux/worktrees/task-\(n % 7)", status: statuses[n % statuses.count],
                             updatedAt: now.addingTimeInterval(-Double(n + 1) * 3_600), archived: false)
        }
        return AgentChatPage(chats: chats, nextCursor: start == 0 ? "20" : nil)
    }

    public func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Capture mock: no chats open")
    }

    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace {
        throw WorkspaceCreationError("Capture mock: no chats open")
    }

    public func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        var changed = chat
        changed.archived = archived
        return changed
    }

    public func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError("Capture mock: no terminal")
    }

    public func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
}
#endif
