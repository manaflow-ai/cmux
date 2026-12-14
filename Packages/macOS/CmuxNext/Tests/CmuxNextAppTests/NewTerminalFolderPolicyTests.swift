import CmuxNextAgentPane
import CmuxNextAppCore
import Foundation
import Testing

struct NewTerminalFolderPolicyTests {
    @Test func liveViewFolderWinsOverPageFolder() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: false,
            viewFolder: "/Users/dev/Projects/cmuxterm-hq",
            pageCwd: "/Users/dev/Projects/cmux"
        )
        #expect(folder == "/Users/dev/Projects/cmuxterm-hq")
    }

    @Test func fallsBackToPageFolderWhenLiveViewHasNoFolderYet() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: false,
            viewFolder: nil,
            pageCwd: "/Users/dev/Projects/cmuxterm-hq"
        )
        #expect(folder == "/Users/dev/Projects/cmuxterm-hq")
    }

    @Test func explicitAgentHomePickStopsFallbackToPageFolder() {
        let folder = NewTerminalFolderPolicy.resolvedAgentTabFolder(
            pickedAgentHome: true,
            viewFolder: nil,
            pageCwd: "/Users/dev/Projects/cmuxterm-hq"
        )
        #expect(folder == nil)
    }

    @Test func homeAndAgentHomePageFoldersAreDropped() {
        let agentHome = AgentHome(base: "/Users/dev/Library/Application Support/cmux-next/agent-home")
        #expect(
            NewTerminalFolderPolicy.resolvedAgentTabFolder(
                pickedAgentHome: false,
                viewFolder: nil,
                pageCwd: NSHomeDirectory(),
                agentHomes: agentHome
            ) == nil
        )
        #expect(
            NewTerminalFolderPolicy.resolvedAgentTabFolder(
                pickedAgentHome: false,
                viewFolder: nil,
                pageCwd: "/Users/dev/Library/Application Support/cmux-next/agent-home/ws-1",
                agentHomes: agentHome
            ) == nil
        )
    }
}
