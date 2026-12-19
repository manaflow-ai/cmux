import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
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
            let root = FileManager.default.temporaryDirectory.appending(path: name)
            let owner = AppTestDaemonOwner(DaemonLauncher(
                configuration: .init(binary: binary, session: name, stateDirectory: root.appending(path: "state"),
                                     exitWithProcess: ProcessInfo.processInfo.processIdentifier),
                environment: { ["HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color"] }))
            let host = try MachineIconTests.sshMachine(services, host: "me@delayed.invalid")
            host.autoConnect = false
            host.isMarkingHostGroup = true
            host.daemon.start {
                DaemonConnection(configuration: .init(terminalEnvironment: nil), endpointProvider: owner.endpointProvider)
            }
            let result: Result<Void, any Error>
            do {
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
        try await PasswordManagerRouteTests.until({ host.daemon.connection != nil && !remote.workspaces.isEmpty },
                                                  within: .seconds(60), report: { "Second daemon never supplied its workspace" })
        let window = try #require(services.windows.active)
        let selected = try #require(remote.workspaces.first?.id)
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
}
