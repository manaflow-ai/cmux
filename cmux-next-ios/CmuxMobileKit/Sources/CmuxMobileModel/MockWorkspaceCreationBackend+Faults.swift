// DEBUG only: mock mode's faults for the in-action states report (`CMUX_MOBILE_FAULTS`, ``MockFaults``).
#if DEBUG
import Foundation

extension MockWorkspaceCreationBackend {
    /// `fork.earlier=hang`: Edit and Resend of an earlier prompt waits for the Mac's copy of the
    /// chat, which never comes. Otherwise mock mode can't copy a chat up to an earlier message
    /// (the protocol's own refusal).
    public func forkAgentChat(_ tab: WorkspaceTab, through seq: Int, in workspace: Workspace) async throws -> WorkspaceTab {
        if MockFaults.mode("fork.earlier") == "hang" {
            try await Task.sleep(for: .seconds(24 * 3600))
        }
        throw WorkspaceCreationError("This Mac can't copy a chat up to an earlier message.", isForPerson: true)
    }

    /// The backend mock mode runs on: one that also lists the Mac's agent chats when a
    /// `chats.list` fault is set (Search Agent Chats in the page menu), else the plain mock.
    public static func withFaults(latency: Duration?) -> MockWorkspaceCreationBackend {
        if MockFaults.mode("chats.list") != nil {
            return latency.map { MockAgentChatsFaultBackend(latency: $0) } ?? MockAgentChatsFaultBackend()
        }
        return latency.map { MockWorkspaceCreationBackend(latency: $0) } ?? MockWorkspaceCreationBackend()
    }
}

/// Mock mode with the Mac's agent chats (`chats.list=MODE`), read as the live backend's are:
/// - `hang`: the first page never comes (the list's loading state);
/// - `fail`: the Mac refuses the list (its failure page);
/// - `empty`: the Mac has no chats;
/// - `refreshing`: the list opened again reads the newest page over the rows it kept, and that
///   read never ends ("Updating…");
/// - `reconnecting`: that read finds the Mac unreachable, and keeps finding it so (Reconnecting,
///   then Showing chats from earlier);
/// - `refreshfail`: the Mac refuses that read (the alert over the rows);
/// - `stall`: older pages never come (Show Older Chats spins);
/// - `pull`: a read after the first takes 30 s (a pull to refresh's wheel).
@MainActor
public final class MockAgentChatsFaultBackend: MockWorkspaceCreationBackend, AgentChatsBackend {
    private var firstReads = 0

    private static func refused() -> WorkspaceCreationError {
        WorkspaceCreationError("Agents on this Mac aren't connected. Try again in a moment.", isForPerson: true)
    }

    public func canListAgentChats(on macID: String) -> Bool { true }

    public func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        let mode = MockFaults.mode("chats.list") ?? ""
        let hang: Duration = .seconds(24 * 3600)
        if cursor == nil {
            firstReads += 1
            let again = firstReads > 1
            switch mode {
            case "hang": try await Task.sleep(for: hang)
            case "fail": try await Task.sleep(for: .milliseconds(600)); throw Self.refused()
            case "empty": try await Task.sleep(for: .milliseconds(400)); return AgentChatPage(chats: [], nextCursor: nil)
            case "refreshing" where again: try await Task.sleep(for: hang)
            case "reconnecting" where again: try await Task.sleep(for: .milliseconds(300)); throw ConnectionInterrupted()
            case "refreshfail" where again: try await Task.sleep(for: .milliseconds(600)); throw Self.refused()
            case "pull" where again: try await Task.sleep(for: .seconds(30))
            default: break
            }
            try await Task.sleep(for: .milliseconds(400))
            return AgentChatPage(chats: Self.page(start: 0), nextCursor: "20")
        }
        if mode == "stall" { try await Task.sleep(for: hang) }
        try await Task.sleep(for: .milliseconds(500))
        let start = Int(cursor ?? "") ?? 0
        return AgentChatPage(chats: Self.page(start: start), nextCursor: start + 20 < 60 ? String(start + 20) : nil)
    }

    /// Chats `start..<start + 20` of the mock Mac, newest first.
    static func page(start: Int) -> [AgentChatListing] {
        let harnesses = ["claude", "codex", "claude", "gemini"]
        let titles = ["Refactor transport layer", "Fix pricing page layout", "Audit runner labels", "Redesign the workspaces list",
                      "Resolve merge conflicts", "Port the tab strip", "Dark mode pass", "Composer keyboard pin"]
        let folders = ["~/Development/cmux", "~/Development/web", "~/fleet", "~/Development/ghostty"]
        let statuses = ["idle", "running", "waiting", "idle", "idle"]
        return (start..<(start + 20)).map { n in
            AgentChatListing(id: "mock-chat-\(n)", title: titles[n % titles.count], harness: harnesses[n % harnesses.count],
                             cwd: folders[n % folders.count], status: statuses[n % statuses.count],
                             updatedAt: Date().addingTimeInterval(-Double(n + 1) * 1_800), archived: false)
        }
    }

    public func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab {
        try await Task.sleep(for: .milliseconds(600))
        return WorkspaceTab(id: "t-\(chat.id)", kind: .agent, title: chat.displayTitle, subtitle: chat.cwd, harness: chat.harness)
    }

    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace {
        throw WorkspaceCreationError("This Mac can't open a chat in a new workspace from here.", isForPerson: true)
    }

    public func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        try await Task.sleep(for: .milliseconds(400))
        var chat = chat
        chat.archived = archived
        return chat
    }

    public func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError(String(localized: "This Mac can't open a terminal from iPhone."), isForPerson: true)
    }

    public func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
}
#endif
