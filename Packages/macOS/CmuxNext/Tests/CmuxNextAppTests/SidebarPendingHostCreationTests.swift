import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextRemote
import CmuxNextServer
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Hold the SSH header back without timing sleeps. A second same-tree daemon
/// substitutes for the SSH transport, so creation can succeed on either daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct SidebarPendingHostCreationTests {
    @Test func newWorkspaceBeforeHeaderUsesOnlyTheSSHSession() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let binary = try #require(SameTreeDaemonBinary.url)
            let name = "cn-group-\(UUID().uuidString.prefix(8).lowercased())"
            let root = URL(fileURLWithPath: "/private/tmp").appending(path: name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let owner = AppTestDaemonOwner(DaemonLauncher(
                configuration: .init(binary: binary, session: name, stateDirectory: root.appending(path: "state"),
                                     exitWithProcess: ProcessInfo.processInfo.processIdentifier),
                environment: { ["HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color"] }))
            let host = try MachineIconTests.sshMachine(services, host: "me@delayed.invalid")
            host.autoConnect = false
            host.isMarkingHostGroup = true
            let result: Result<Void, any Error>
            do {
                let endpoint = try await owner.endpointProvider()
                host.daemon.start {
                    DaemonConnection(endpoint: endpoint, configuration: .init(terminalEnvironment: nil))
                }
                try await Self.exercise(services, host)
                result = .success(())
            } catch { result = .failure(error) }
            await host.daemon.shutdownConnectionAndWait()
            host.close()
            _ = services.machines.removeSSH(host.machineID)
            if await owner.reap() { try? FileManager.default.removeItem(at: root) }
            else { Issue.record("Second daemon did not exit") }
            try result.get()
        }
    }

    private static func exercise(_ services: AppServices, _ host: SSHMachineSession) async throws {
        let local = services.daemon.store, remote = host.daemon.store
        try await PasswordManagerRouteTests.until({ host.daemon.connection != nil },
                                                  report: { "Second daemon startup: \(host.daemon.startup)" })
        // Only the local window gets automatic first-workspace restoration.
        // Seed a known member on the second daemon before pressing New Workspace.
        let connection = try #require(host.daemon.connection)
        let member = try await connection.createWorkspace(name: "Remote member")
        try await PasswordManagerRouteTests.until({ remote.workspace(key: member.key) != nil })
        let window = try #require(services.windows.active)
        let selected = try #require(remote.workspace(key: member.key)?.id)
        let localIDs = Set(local.workspaces.map(\.id)), remoteIDs = Set(remote.workspaces.map(\.id))
        window.state.workspaceID = selected
        window.sidebar.model.setSections([])
        let user = ActionInvocation(target: ActionTargetRef(kind: .window, id: window.state.id), origin: .user)
        let design = window.sidebar.container.sidebarView.design
        let saved = design.sidebarSections
        defer { design.sidebarSections = saved }
        design.sidebarSections.plus = .off
        #expect(WorkspaceCreationAction.destination(services, user, window) == nil)
        design.sidebarSections.plus = .full
        try #require(WorkspaceCreationAction.destination(services, user, window) == host.machineID)
        try checkTransportLoss(services, host, selected: selected)
        #expect(Set(remote.workspaces.map(\.id)) == remoteIDs)
        #expect(Set(local.workspaces.map(\.id)) == localIDs)
        let run = services.registry.capturingRun { _ = services.registry.perform("newTab", invocation: user) }
        try #require(!run.work.isEmpty)
        for task in run.work {
            if let failure = await task.value { throw failure }
        }
        try await PasswordManagerRouteTests.until({ remote.workspaces.count == remoteIDs.count + 1 })
        #expect(Set(remote.workspaces.map(\.id)).subtracting(remoteIDs).count == 1)
        #expect(Set(local.workspaces.map(\.id)) == localIDs)
        #expect(host.isMarkingHostGroup)
    }

    /// Automatic SSH redial leaves a working local socket. Both shortcuts must
    /// refuse synchronously, before a mutation can be queued on that socket.
    private static func checkTransportLoss(_ services: AppServices, _ host: SSHMachineSession, selected: String) throws {
        let window = try #require(services.windows.active)
        let design = window.sidebar.container.sidebarView.design
        let saved = design.sidebarSections
        defer { design.sidebarSections = saved }
        try #require(host.daemon.isLive)
        host.linkStatus = .reconnecting
        let row = try #require(MachineSectionRow.rows(services.machines, health: services.machineHealth).first { $0.id == host.machineID })
        #expect(!row.isConnected)
        #expect(row.isConnecting)
        for style in [SidebarPlusStyle.compact, .full] {
            design.sidebarSections.plus = style
            for action: ActionID in ["newTab", "newTab.default"] {
                let work = services.registry.capturingWork {
                    let reason = services.registry.capturingRefusal {
                        _ = services.registry.perform(action, invocation: ActionInvocation(origin: .user))
                    }
                    #expect(reason == WorkspaceVerbStrings.machineNotConnected)
                }
                #expect(work.isEmpty)
                #expect(window.state.workspaceID == selected)
            }
        }
        host.linkStatus = .connected
        let recovered = try #require(MachineSectionRow.rows(services.machines, health: services.machineHealth).first { $0.id == host.machineID })
        #expect(recovered.isConnected)
        #expect(!recovered.isConnecting)
    }
}
