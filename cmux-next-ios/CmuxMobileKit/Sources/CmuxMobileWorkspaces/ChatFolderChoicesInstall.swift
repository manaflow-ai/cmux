#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import SwiftUI

extension WorkspaceCreator {
    /// The chat composer's folder chip before the first message reads what the inline composer's
    /// folder chip reads (``AgentSessionDirectory/folderChoices``): the Mac's recent folders
    /// (``taskFolders(on:)``) and Browse Folders…, whose Use This Folder hands the folder to the chat.
    public func installChatFolderChoices(in directory: AgentSessionDirectory = .shared) {
        directory.folderChoices = { [weak self] (macID: String, macName: String) -> ChatFolderChoices in
            guard let self else { return ChatFolderChoices(recent: []) }
            let folders = self.folders
            var browser: (@MainActor (_ choose: @escaping @MainActor (String) -> Void) -> AnyView)?
            if folders.offersBrowsing(on: macID) {
                browser = { (choose: @escaping @MainActor (String) -> Void) -> AnyView in
                    AnyView(ChatFolderBrowserSheet(folders: folders, macID: macID, macName: macName, choose: choose))
                }
            }
            return ChatFolderChoices(recent: self.taskFolders(on: macID), browser: browser)
        }
    }
}

/// Browse Folders… from a chat's folder chip: the first-use note the first time for this Mac (the
/// Workspaces page's alert, as a page here: the chat may be open outside that page), then the
/// folder browser in choosing mode, whose Use This Folder picks the folder on screen.
struct ChatFolderBrowserSheet: View {
    let folders: MacFolderBrowsing
    let macID: String
    let macName: String
    let choose: @MainActor (String) -> Void
    @State private var acknowledged = false

    var body: some View {
        if acknowledged || folders.access.choice(for: macID) == .allow {
            MacFolderBrowser(folders: folders, session: MacFolderBrowsing.Session(macID: macID, macName: macName, choosing: true)) { path, _ in
                choose(path)
            }
        } else {
            VStack(spacing: 16) {
                Image(systemName: "folder")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(MacFolderPrompts.title(macName))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(MacFolderPrompts.message(macName))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("OK") {
                    // As the Workspaces page's note: it only informs, OK goes on to the folders.
                    folders.access.setChoice(.allow, for: macID)
                    acknowledged = true
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
                .accessibilityIdentifier("folders.ask.ok")
            }
            .padding(24)
            .presentationDetents([.medium])
        }
    }
}
#endif
