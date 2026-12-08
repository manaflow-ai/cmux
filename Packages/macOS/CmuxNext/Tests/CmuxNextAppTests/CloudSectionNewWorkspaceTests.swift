import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
@testable import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextTabs
import Foundation
import Testing

/// cmux#46021: a double-click in the sidebar's empty space below a Cloud workspace's row (its machine's section) made a
/// terminal workspace on that Cloud machine: the section names the machine, and a Cloud machine's daemon hosts no New
/// Tab page, so its new workspace got a terminal. A new workspace from a Cloud machine's section is now a workspace on
/// this Mac whose chat composer has Cloud picked (New Cloud Chat's seed); its first send starts the chat in Cloud.
@MainActor @Suite(.serialized)
struct CloudSectionNewWorkspaceTests {
    @Test func aCloudMachinesSectionAsksForACloudChatComposer() {
        let rules = SidebarBridgeRules()
        #expect(rules.newWorkspace(machine: true, group: false, localWindow: true, windowDaemon: true, cloudMachine: true) == .cloudChat)
        #expect(rules.newWorkspace(machine: true, group: true, localWindow: true, windowDaemon: true, cloudMachine: true) == .cloudChat,
                "a double-click in a group's empty part under a Cloud row is a Cloud composer too")
        #expect(rules.newWorkspace(machine: true, group: false, localWindow: false, windowDaemon: true, cloudMachine: true) == .cloudChat)
        // Any other machine keeps its own workspace (an SSH host's, a server's, this Mac's).
        #expect(rules.newWorkspace(machine: true, group: false, localWindow: true, windowDaemon: true) == .onMachine)
        // Cloud off by policy: the app lists no daemon for the machine, and the old rule decides, as before.
        #expect(rules.newWorkspace(machine: false, group: false, localWindow: true, windowDaemon: true, cloudMachine: true)
                == rules.newWorkspace(machine: false, group: false, localWindow: true, windowDaemon: true))
    }

}
