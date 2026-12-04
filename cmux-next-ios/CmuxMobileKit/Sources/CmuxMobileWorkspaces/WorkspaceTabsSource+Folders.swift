#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation

/// New Chat in Folder… from a workspace's Agent Chats: the Mac's whole file system, and a new
/// agent chat in any folder of it, in a new workspace that then opens.
extension WorkspaceTabsSource {
    /// The Mac's folders, when this phone can browse them now.
    var folderBrowsing: (any MacFolderBrowsing)? {
        guard let workspace, let browsing = creator?.backend as? any MacFolderBrowsing,
              browsing.canBrowseFolders(on: workspace.macID) else { return nil }
        return browsing
    }

    /// Starts `start` in `folder` on this workspace's Mac and opens the new workspace on its chat.
    /// Returns a refusal in the person's words, nil once it opened.
    func startChat(inFolder folder: String, start: AgentChatStart) async -> String? {
        guard let workspace, let browsing = creator?.backend as? any MacFolderBrowsing else {
            return FolderText.notConnected
        }
        do {
            let created = try await browsing.startChat(inFolder: folder, start: start, on: workspace.macID)
            if let tab = created.tabs.first { store.requestOpen(tabID: tab.id, in: created.id) }
            showsAgentChats = false
            openWorkspace?(created)
            CmuxMobileTheme.standard.haptics.success()
            return nil
        } catch {
            CmuxMobileTheme.standard.haptics.error()
            return Self.personMessage(error, macName: macName)
        }
    }
}
#endif
