#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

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

/// The open page's notice (``WorkspaceTabsSource/activePageNotice``) as the connection banner's
/// toast over the page, just under its top bar (the page's own top inset, `pageTopInset`): it
/// covers neither Back nor the title, and never the page's key row or composer. Its own view, so
/// what it reads (the active tab, its terminal or chat) redraws only it.
struct WorkspacePageNotice: View {
    let source: WorkspaceTabsSource

    var body: some View {
        // What closed on the Mac under the page (+ClosedUnderYou) comes first: it is said once.
        // While that Mac is not linked, the connection's line comes first (the notice waits).
        ConnectionToast(source.closeNoticeYields
                        ? source.activePageNotice ?? source.closeNoticePage
                        : source.closeNoticePage ?? source.activePageNotice)
            .id(source.activeTabID)
            .padding(.top, source.pageTopInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea(edges: .top)
    }
}
#endif
