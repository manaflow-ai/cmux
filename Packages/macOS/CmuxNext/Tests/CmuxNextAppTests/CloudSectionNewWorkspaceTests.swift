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

    /// The issue's other half: a terminal on a remote machine comes from Ctrl-` (New Terminal Tab) inside one of its
    /// workspaces, which makes its tab on the daemon owning the focused pane (`TabLifecycle.newTerminal`,
    /// `AppServices.daemon(for:)`) under that workspace's key: the remote machine's, never this Mac's.
    @Test func ctrlBacktickInARemoteWorkspaceTargetsThatMachine() throws {
        let services = MachineIconTests.services()
        services.machines.local.store.apply(snapshot: DaemonTree(registryID: "s-local"))
        let remote = try MachineIconTests.sshMachine(services, host: "me@remote-terminal.invalid", name: "Remote terminal")
        let pane = PaneSnapshot(id: PaneID(rawValue: 7), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 7), title: "chat")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        remote.daemon.store.apply(snapshot: DaemonTree(registryID: "s-remote-terminal", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "ws-remote-terminal"), name: "Remote chat", screens: [screen]),
        ]))
        let model = try #require(remote.daemon.store.workspaces.first?.screens.first?.panes.first)

        #expect(services.daemon(for: model) === remote.daemon, "a new terminal there would open on \(services.daemon(for: model).machineID)")
        #expect(services.workspaceKey(of: model)?.rawValue == "ws-remote-terminal")
    }
}
