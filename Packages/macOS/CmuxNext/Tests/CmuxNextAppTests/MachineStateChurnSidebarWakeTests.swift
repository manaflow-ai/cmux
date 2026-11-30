import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Testing

/// Leo, 2026-11-29: "cmux is chugging rn and has been for the past few hours why man we need to get a handle on this and
/// fix this in the app". His NIGHTLY had 216 running VMs whose links restart a few times a minute (15 of 216 `carrier
/// serve` links under 5 minutes old). The sidebar rows pass reads every machine's link and daemon state, so a retry that
/// wrote the same failure or the same disconnect again woke the pass over every machine's workspaces. A write that
/// changes nothing must wake nothing: an idle window runs no pass, and a repeat of a machine's state runs none either.
@MainActor @Suite(.serialized)
struct MachineStateChurnSidebarWakeTests {
    static let machines = 176

    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    private static func remoteTree(_ machine: Int) -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "zsh")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        return DaemonTree(registryID: "s-churn-\(machine)", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "churn-\(machine)"), name: "vm \(machine)", screens: [screen]),
        ])
    }

    /// The rows-pass wakes and `sidebar.pass` runs of `change`, run on a whole window with `machines` remote machines
    /// once the window is idle.
    private static func wakes(prepare: @MainActor ([SSHMachineSession]) -> Void = { _ in }, of change: @MainActor ([SSHMachineSession]) -> Void) async throws -> (wakes: Int, passes: Int, idlePasses: Int) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        var remotes: [SSHMachineSession] = []
        for machine in 0..<machines {
            let host = try SSHHost(destination: SSHDestination(parsing: "test@churn-\(machine).invalid")).named("Churn \(machine)")
            let remote = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-churn-unused-\(UUID().uuidString)")),
                                           environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(remote)
            remote.daemon.store.apply(snapshot: remoteTree(machine))
            remote.daemon.store.markFailed("link dropped")
            remotes.append(remote)
        }
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        var local = remoteTree(-1)
        local.registryID = "s-local"
        store.apply(snapshot: local)
        let controller = try #require(services.windows.openWindow(workspaces: ["churn--1"], frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close() }
        prepare(remotes)
        for _ in 0..<10 { await drainMain() }
        try await Task.sleep(for: .milliseconds(100))
        await drainMain()

        // Idle: nothing changes, nothing runs.
        BenchSpans.begin()
        try await Task.sleep(for: .milliseconds(300))
        await drainMain()
        let idlePasses = BenchSpans.end().filter { $0.name == "sidebar.pass" }.count

        let wakes = ObservationWakes()
        BenchSpans.begin()
        ObservationWakes.$current.withValue(wakes) { change(remotes) }
        await drainMain()
        try await Task.sleep(for: .milliseconds(100))
        await drainMain()
        let passes = BenchSpans.end().filter { $0.name == "sidebar.pass" }.count
        let sidebar = wakes.bySite.filter { $0.key.contains("Sidebar") }.values.reduce(0, +)
        print("MACHINECHURN machines=\(machines) idle_passes=\(idlePasses) wakes=\(sidebar) passes=\(passes) sites=\(wakes.bySite)")
        return (sidebar, passes, idlePasses)
    }

    /// A retry that fails the same way again (each of 176 machines) wakes no sidebar observer and runs no rows pass.
    @Test(.timeLimit(.minutes(3)))
    func theSameFailureAgainWakesNoRowsPass() async throws {
        let cost = try await Self.wakes { remotes in
            for remote in remotes { remote.daemon.store.markFailed("link dropped") }
        }
        #expect(cost.idlePasses == 0, "an idle window ran \(cost.idlePasses) rows passes")
        #expect(cost.wakes == 0, "a repeat of each machine's failure woke the sidebar \(cost.wakes) times")
        #expect(cost.passes == 0, "a repeat of each machine's failure ran \(cost.passes) rows passes")
    }

    /// A disconnect reported again with the same reason (each of 176 machines) does the same.
    @Test(.timeLimit(.minutes(3)))
    func theSameDisconnectAgainWakesNoRowsPass() async throws {
        let disconnect: @MainActor ([SSHMachineSession]) -> Void = { remotes in
            for remote in remotes { _ = DaemonConnectionChange.disconnected("gone").apply(to: remote.daemon.store) }
        }
        let cost = try await Self.wakes(prepare: disconnect, of: disconnect) // the first is a change; the measured repeat is none
        #expect(cost.idlePasses == 0, "an idle window ran \(cost.idlePasses) rows passes")
        #expect(cost.wakes == 0, "a repeat of each machine's disconnect woke the sidebar \(cost.wakes) times")
        #expect(cost.passes == 0, "a repeat of each machine's disconnect ran \(cost.passes) rows passes")
    }
}
