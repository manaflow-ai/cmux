#if os(iOS)
import Testing
@testable import CmuxMobileWorkspaces

/// The New Workspace panel's words come from the Workspaces catalog (before, its rows were literals
/// drawn verbatim, English in every language). Each resolves to its text, not its key.
@Suite struct ComposeTextTests {
    @Test func rowsResolveFromTheCatalog() {
        #expect(ComposeText.newTerminal == "New Terminal Workspace")
        #expect(ComposeText.newTerminalDetail("Studio") == "A shell on Studio")
        #expect(ComposeText.newBrowser == "New Browser Workspace")
        #expect(ComposeText.newBrowserDetail("Studio") == "A web page on Studio")
        #expect(ComposeText.browseFolders == "Browse Folders…")
        #expect(ComposeText.browseFoldersDetail("Studio") == "Any folder on Studio")
        #expect(ComposeText.openFolder == "Open Folder…")
        #expect(ComposeText.openFolderDetail == "Type a path")
        #expect(ComposeText.newGroup == "New Workspace Group…")
        #expect(ComposeText.newGroupDetail == "Keep workspaces together")
        #expect(ComposeText.newAgentChat == "New Agent Chat")
        #expect(ComposeText.newAgentChatDetail("Studio") == "In a folder on Studio")
        #expect(ComposeText.newAgentChatDetailAnyMac == "In a folder on one of your Macs")
        #expect(ComposeText.newAgentWorkspace("Claude") == "New Claude Workspace")
        #expect(ComposeText.agentInTerminal("Codex") == "Codex in a terminal")
        #expect(ComposeText.newAgentWorkspaceAny == "New Agent Workspace")
        #expect(ComposeText.inTerminal == "In a terminal")
        #expect(ComposeText.openRecent == "Open Recent")
        #expect(ComposeText.mac == "Mac")
        #expect(ComposeText.expanded == "Expanded")
        #expect(ComposeText.collapsed == "Collapsed")
        #expect(ComposeText.hidesChoices == "Hides the choices")
        #expect(ComposeText.showsChoices == "Shows the choices")
    }
}
#endif
