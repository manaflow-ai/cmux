import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Observation
import Testing

/// hang-watch 0f505ea121 (cmuxterm-hq#42807): Leo's NIGHTLY spent 2.5-3.4 s of one main-thread turn in the sidebar
/// rows pass's re-arm (`SidebarSameTurn.observe` -> `SingleArmedTracking.track` -> `withObservationTracking` ->
/// `ObservationRegistrar.registerTracking`). This measures one rows pass (`SidebarBridge.passSections`) untracked and
/// tracked, at 0, 176 and 650 remote machines, so the cost of arming its observation is the difference.
@MainActor @Suite(.serialized)
struct SidebarRowsPassArmCostTests {
    static let localWorkspaces = 48

    struct Cost: CustomStringConvertible {
        var machines = 0, untrackedMs = 0.0, trackedMs = 0.0
        var armMs: Double { max(0, trackedMs - untrackedMs) }
        var description: String {
            String(format: "ROWSARM machines=%d untracked_ms=%.2f tracked_ms=%.2f arm_ms=%.2f", machines, untrackedMs, trackedMs, armMs)
        }
    }

    private static func drainMain() async { for _ in 0..<80 { await Task.yield() } }

    private static func tree(_ name: String, workspaces count: Int) -> DaemonTree {
        let workspaces = (0..<count).map { index -> WorkspaceSnapshot in
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(index + 1)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), title: "zsh")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "\(name)-ws-\(index)"),
                                     name: "\(name) \(index)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-\(name)", workspaces: workspaces)
        tree.personal = PersonalState(workspaces: (0..<count).map {
            PersonalWorkspace(sessionID: "s-\(name)", workspaceKey: WorkspaceKey(rawValue: "\(name)-ws-\($0)"), index: $0)
        })
        return tree
    }

    private static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func cost(machines: Int, runs: Int = 7) async throws -> Cost {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        for machine in 0..<machines {
            let destination = try SSHHost(destination: SSHDestination(parsing: "test@arm-\(machine).invalid")).named("Arm \(machine)")
            let remote = SSHMachineSession(host: destination, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-arm-unused-\(UUID().uuidString)")),
                                           environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(remote)
            remote.daemon.store.apply(snapshot: tree("vm-\(machine)", workspaces: 2))
        }
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree("local", workspaces: localWorkspaces))
        let controller = try #require(services.windows.openWindow(workspaces: (0..<localWorkspaces).map { "local-ws-\($0)" },
                                                                  frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        for _ in 0..<5 { await drainMain() }
        let window = controller.state
        func pass() { _ = SidebarBridge.passSections(services, window: window) }
        pass() // warm
        var untracked: [Double] = [], tracked: [Double] = []
        for _ in 0..<runs {
            var start = ContinuousClock.now
            pass()
            untracked.append(ms(.now - start))
            start = .now
            withObservationTracking { pass() } onChange: {}
            tracked.append(ms(.now - start))
        }
        return Cost(machines: machines, untrackedMs: median(untracked), trackedMs: median(tracked))
    }

    @Test(.timeLimit(.minutes(6)))
    func armingTheRowsPassMeasured() async throws {
        for machines in [0, 176, 650] { print(try await Self.cost(machines: machines)) }
    }
}
