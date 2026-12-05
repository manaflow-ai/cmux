#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel

/// The open page's own notice for the workspace's top toast (`WorkspaceScreen`): what a terminal
/// or chat used to say in its dock, a send that did not go and the connection's line, said over
/// the page instead (Aziz, 2026-12-04: "no reconnecting or mini-notifications should appear here
/// in the composer bar, move everything to the top overlaying toast").
extension WorkspaceTabsSource {
    /// The active tab's notice: its terminal's (``TerminalTabContent/pageNotice(for:)``), or its
    /// chat's, the agent tab's or the terminal's chat face (``AgentChatStore/pageNotice``). It makes
    /// no terminal host; a chat's store is the one its page shows (made by the first of the two
    /// to read it, as the page and its accessory do).
    var activePageNotice: PageNotice? {
        guard let id = activeTabID, let tab = entry(id)?.tab, let workspace = listedWorkspace else { return nil }
        switch tab.kind {
        case .agent:
            return chatStore(tab, workspace).pageNotice
        case .terminal:
            let faces = pairFaces(tab, in: workspace)
            if faces.offered, face(of: tab, faces: faces) == .chat {
                guard faces.chatEnabled, let chat = terminalChatSessionID(tab, in: workspace) else { return nil }
                return terminalChatStore(tab, in: workspace, chatSession: chat, faces: faces).pageNotice
            }
            return terminal.pageNotice(for: tab)
        case .browser, .simulator:
            return nil
        }
    }
}
#endif
