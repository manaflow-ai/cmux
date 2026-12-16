import CmuxNextDaemon
import CmuxNextSidebar

/// What a sidebar row shows of its agent chat, which has no shell or hooks to report a branch or a status
/// (`sidebar.workspaceRow.branch`, `agentStatus`): read from the chat's session, local or on a Cloud machine.
enum SidebarChatRowFacts {
    /// The row's folder: the face rules' (the first tab that reports one; an idle shell at home beside a chat names none),
    /// else the folder the row's chat session runs in (acpmux `cwd`), shortened as a shell's prompt writes it: this Mac's
    /// home as `~`, another computer's account home as `~`.
    static func directory(_ face: String?, chat: AgentSessionRef?, local: Bool, mapping: SidebarMapping) -> String? {
        if let face { return face }
        guard let folder = chat.flatMap({ AgentTurnStateStore.shared.folder(for: $0) }), !folder.isEmpty else { return nil }
        return local ? mapping.abbreviate(folder) : SidebarMapping.abbreviateRemote(folder)
    }

    /// The row's Git branch: its folder tab's (a terminal's shell reports it), else, when no tab reports a folder and the
    /// row names its chat's session folder (``directory(_:chat:local:mapping:)``), that folder's branch as acpmux reads it.
    static func branch(folder: TabModel?, chat: AgentSessionRef?) -> String? {
        if let folder { return folder.gitBranch.flatMap { $0.isEmpty ? nil : $0 } }
        return chat.flatMap { AgentTurnStateStore.shared.branch(for: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The row's Agent status words for its agent chat (``SidebarWorkspace/chatStatus``); nil without a chat.
    static func statusTitle(of chat: AgentSessionRef?) -> String? {
        chat.map { status(AgentTurnStateStore.shared.state(for: $0)).title }
    }

    /// The row's Agent status for an agent chat (working, waiting for input, or idle), in the Priority view's words.
    /// A finished chat reads idle: a row never says Done (its unread dot does).
    static func status(_ state: AgentTurnState?) -> SidebarStatusSection {
        switch state {
        case .working?: .working
        case .needsInput?: .needsYou
        case .failed?, .lost?: .failed
        case .done?, nil: .idle
        }
    }
}
