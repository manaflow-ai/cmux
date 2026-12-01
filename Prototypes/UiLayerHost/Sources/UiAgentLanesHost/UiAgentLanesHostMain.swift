import AppKit
import CmuxNextAgentLanes
import Foundation
import UiShellShootKit

// The UI shell's CmuxNextAgentLanes host: `cmux-ui-agentlanes --shoot DIR [--scene dock-menu]`. It links the
// AgentLanes module and what it needs (CmuxNextUiAgentLanesModules), not the app composition root, so an AgentLanes
// change rebuilds that module and this host's link; the leaf shell (cmux-ui-layer) never waits on it.

@main
@MainActor
struct UiAgentLanesHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        let usage = "usage: cmux-ui-agentlanes --shoot DIR [--scene S] [--variant V] [--appearance light,dark] | --list\n"
        FileHandle.standardError.write(Data(usage.utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [UiShellScene(name: "dock-menu", module: "CmuxNextAgentLanes", keeping: AgentLanesUiScene.show)]
        #else
        []
        #endif
    }
}
