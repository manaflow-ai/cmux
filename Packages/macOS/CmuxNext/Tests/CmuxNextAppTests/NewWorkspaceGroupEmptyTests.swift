import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A person's New Workspace Group (Ctrl-Cmd-G, File > New Workspace Group, the sidebar's + menu) makes an empty
/// group, as classic cmux's does (and its sidebar menu's New Empty Workspace Group). On cmux NEXT it took the
/// workspace on screen into the new group (the handler fell back to the shown workspace), and a named empty
/// group was deleted when its name editor closed, so no empty group could be made (julian's 2.0 report:
/// "you can't create an empty group without grouping open items"). Real daemon, app launch window.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewWorkspaceGroupEmptyTests {
    private struct Launched {
        let services: AppServices
        let root: URL

        func stop() async {
            if let connection = services.daemon.connection, let identity = services.daemon.identity {
                _ = try? await connection.request(ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation, endTerminals: true),
                                                  timeout: .seconds(10))
            }
            services.daemon.shutdownConnection()
            for controller in services.windows.controllers { controller.window?.close() }
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func launch() async throws -> Launched {
        let binary = try #require(SameTreeDaemonBinary.url)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cn-egrp-\(UUID().uuidString.prefix(8))")
        let session = "cn-egrp-\(UUID().uuidString.prefix(8).lowercased())"
        let launcher = DaemonLauncher(
            configuration: .init(binary: binary, session: session, stateDirectory: root.appendingPathComponent("state")),
            environment: { ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color"] })
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.palette.bindRegistryActions()
        services.windows.ordersWindowsIn = false
        services.daemon.start {
            DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil, sessionEvents: true), endpointProvider: launcher.endpointProvider)
        }
        services.windows.restoreWhenLoaded()
        try await PinnedPageTests.until({
            services.windows.active.flatMap { services.windows.registry.members(of: $0.state.id).first } != nil
                && services.machines.local.store.personal.isLoaded
        }, within: .seconds(90))
        return Launched(services: services, root: root)
    }

    /// The personal group the shown workspace is in, nil when it is loose.
    private static func groupOfShown(_ services: AppServices) -> WorkspaceGroupID? {
        guard let shown = AppActionContext(services: services).scope().workspace,
              let qualified = WindowProfiles.qualified(shown.id, machines: services.machines) else { return nil }
        return services.machines.local.store.personal.workspace(session: qualified.session, key: qualified.key)?.group
    }

    /// The groups whose members include no live workspace.
    private static func members(of group: WorkspaceGroupID, _ services: AppServices) -> Int {
        services.machines.local.store.personal.workspaces.filter { $0.group == group }.count
    }

    /// Ctrl-Cmd-G with a name (the palette asks for one): the group is made empty, and the shown workspace stays
    /// where it was. Before the fix the shown workspace moved into the new group.
    @Test func aPersonsNewWorkspaceGroupIsEmptyAndLeavesTheShownWorkspaceLoose() async throws {
        let launched = try await Self.launch()
        let services = launched.services, personal = services.machines.local.store.personal
        let before = Self.groupOfShown(services)

        let ran = services.registry.perform("newWorkspaceGroup", invocation: ActionInvocation(
            arguments: ["name": .string("empty-by-key")], origin: .user))
        try await PinnedPageTests.until({ personal.groups.contains { $0.name == "empty-by-key" } }, within: .seconds(30),
                                        report: { "groups \(personal.groups.map(\.name))" })
        let group = try #require(personal.groups.first { $0.name == "empty-by-key" }?.id)
        // Let any member write the old path sent land before reading.
        try await Task.sleep(for: .seconds(2))
        let after = Self.groupOfShown(services), count = Self.members(of: group, services)

        await launched.stop()

        #expect(ran)
        #expect(count == 0, "the new group took \(count) workspace(s); a person's New Workspace Group is empty")
        #expect(after == before, "the shown workspace moved from \(String(describing: before)) to \(String(describing: after))")
    }

    /// The unnamed Ctrl-Cmd-G: its name editor opens on an empty group; once the person names it, closing the
    /// editor keeps it. Before the fix the named empty group was deleted when the editor closed.
    @Test func anEmptyGroupThePersonNamesStaysWhenItsEditorCloses() async throws {
        let launched = try await Self.launch()
        let services = launched.services, personal = services.machines.local.store.personal
        let window = try #require(services.windows.active?.state.id)
        let sidebar = try #require(services.windows.controller(for: window)?.sidebar)
        let known = Set(personal.groups.map(\.id))

        _ = services.registry.perform("newWorkspaceGroup", invocation: ActionInvocation(origin: .user))
        try await PinnedPageTests.until({ personal.groups.contains { !known.contains($0.id) } }, within: .seconds(30),
                                        report: { "groups \(personal.groups.map(\.name))" })
        let group = try #require(personal.groups.first { !known.contains($0.id) }?.id)
        let shown = sidebar.model.groupID(personal: group.rawValue)

        // The person types a name and presses Return: the rename, then the editor's end.
        sidebar.handle(.renameGroup(shown, "Later"))
        sidebar.handle(.groupEditorEnded(shown))
        try await PinnedPageTests.until({ personal.groups.first { $0.id == group }?.name == "Later" }, within: .seconds(30),
                                        report: { "groups \(personal.groups.map(\.name))" })
        // A delete the editor's end sent would land within this.
        try await Task.sleep(for: .seconds(2))
        let kept = personal.groups.first { $0.id == group }, count = Self.members(of: group, services)

        await launched.stop()

        #expect(kept != nil, "the named empty group was deleted when its editor closed")
        #expect(count == 0)
    }
}
