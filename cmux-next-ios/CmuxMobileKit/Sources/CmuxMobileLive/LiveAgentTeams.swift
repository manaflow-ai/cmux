import CmuxMobileModel
import Foundation

/// The Mac's agent chats are not on this iPhone (their acpmux client is gone): the Chats list
/// is empty and every chat step says so. What stays is Launch Claude Teams and Launch Codex
/// Teams, which are terminals: `new-tab {pane}` beside the tab, then the team's line typed
/// into it (`cd '<folder>' && clear` first when the folder can be typed safely).
extension LiveWorkspaceCreationBackend: AgentChatsBackend {
    public func canListAgentChats(on macID: String) -> Bool { false }

    public func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {
        throw WorkspaceCreationError(Self.agentsNotConnected, isForPerson: true)
    }

    public func launchAgentTeams(_ teams: AgentTeamsLaunch, beside tab: WorkspaceTab?, folder: String?,
                                 in workspace: Workspace) async throws -> WorkspaceTab {
        guard canManage(on: workspace.macID), let client = sync.daemon, let tree = sync.tree else {
            throw WorkspaceCreationError("Not connected")
        }
        guard let place = tab.flatMap({ tree.tabPlaces[$0.id] }) ?? tree.panes[workspace.id].map({ DaemonTree.TabPlace(pane: $0, index: 0) }) else {
            throw WorkspaceCreationError("The Mac doesn't list this workspace's panes")
        }
        // The Mac opens the tab in the focused tab's folder; a new tab here starts in the
        // pane's, so it changes to that folder first when it can be typed safely.
        let line = (folder.flatMap(Self.changeDirectoryLine) ?? "") + teams.line
        do {
            let reply = try await client.request("new-tab", params: ["pane": place.pane])
            guard let surface = (try WorkspaceSync.check(reply)["data"] as? [String: Any])?["surface"] as? Int else {
                throw WorkspaceCreationError("The Mac didn't say which tab it opened")
            }
            try WorkspaceSync.check(await client.request("send", params: ["surface": surface, "text": line]))
            let id = DaemonTree.tabID(surface: surface)
            let listed = try await sync.listNow()
            guard let made = listed.workspaces.first(where: { $0.id == workspace.id })?.tabs.first(where: { $0.id == id })
                ?? listed.workspaces.flatMap(\.tabs).first(where: { $0.id == id }) else {
                throw WorkspaceCreationError("The new tab didn't appear on the Mac")
            }
            return made
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }
}
