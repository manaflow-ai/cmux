import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// The sidebar pass at Leo's fleet size (cmux#67633: 583 machines in `cmux app machines`). One pass orders each
/// machine's rows once (`PersonalSidebar.order` / `mixedSections`) and draws each machine header's icon
/// (`MachineRegistry.withMachineIcons`). Each bench prints one line for the PR's table. Timings come from one
/// runner and one harness; `before` passes every session's rows to `order`, as the pass did before cmux#67633.
@MainActor @Suite(.serialized) struct SidebarFleetScaleBenchTests {
    static let machines = 583
    static let localWorkspaces = 200
    static let rowsPerMachine = 5
    static let runs = 10

    static func session(_ index: Int) -> String { index == 0 ? "s-local" : "s-\(index)" }

    static func models(_ index: Int) -> [WorkspaceModel] {
        let count = index == 0 ? localWorkspaces : rowsPerMachine
        return (0..<count).map { row in
            WorkspaceModel(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(row + 1)),
                                             key: WorkspaceKey(rawValue: "k\(row)"), name: "k\(row)"))
        }
    }

    /// Every machine's rows, interleaved by personal index so the global order is a real sort.
    static func rows() -> [PersonalWorkspace] {
        (0..<machines).flatMap { machine in
            (0..<(machine == 0 ? localWorkspaces : rowsPerMachine)).map { row in
                PersonalWorkspace(sessionID: session(machine), workspaceKey: WorkspaceKey(rawValue: "k\(row)"),
                                  index: (row * machines + machine) * 7 % 100_003)
            }
        }
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    static func time(_ body: () -> Void) -> Double {
        let clock = ContinuousClock()
        body() // warm
        let elapsed = clock.measure { for _ in 0..<runs { body() } }
        return ms(elapsed) / Double(runs)
    }

    /// `PersonalSidebar.order` once per machine: every session's rows (before) against the machine's own (after).
    @Test func orderPerMachineAtFleetScale() throws {
        let personal = PersonalStore()
        personal.workspaces = Self.rows()
        let inputs = (0..<Self.machines).map { (Self.models($0), Self.session($0)) }
        var before: [[String]] = [], after: [[String]] = []
        let beforeMs = Self.time {
            before = inputs.map { models, session in
                PersonalSidebar.order(models, rows: personal.workspaces(session: session), orderedRows: personal.workspacesInOrder).map(\.id)
            }
        }
        let afterMs = Self.time {
            after = inputs.map { models, session in
                PersonalSidebar.order(models, rows: personal.workspaces(session: session),
                                      orderedRows: personal.workspacesInOrder(session: session)).map(\.id)
            }
        }
        print("FLEET-BENCH order machines=\(Self.machines) rows=\(personal.workspaces.count) before_pass_ms=\(String(format: "%.3f", beforeMs)) after_pass_ms=\(String(format: "%.3f", afterMs))")
        #expect(before == after, "the per-session rows order each machine as every session's rows did")
    }

    /// `PersonalSidebar.mixedSections` once per machine (the `personal-mixed-order-v1` path).
    @Test func mixedSectionsPerMachineAtFleetScale() throws {
        let personal = PersonalStore()
        personal.workspaces = Self.rows()
        let inputs = (0..<Self.machines).map { (Self.models($0), Self.session($0)) }
        let passMs = Self.time {
            for (models, session) in inputs {
                _ = PersonalSidebar.mixedSections(models, groups: [], session: session, personal: personal, keepsEmptyGroups: false)
            }
        }
        print("FLEET-BENCH mixedSections machines=\(Self.machines) rows=\(personal.workspaces.count) pass_ms=\(String(format: "%.3f", passMs))")
    }

    /// `MachineRegistry.withMachineIcons` over one header per machine, each a Cloud record in the home registry.
    @Test func withMachineIconsAtFleetScale() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let records = (0..<Self.machines).map { index in
            SessionRecord(id: Self.session(index), machineName: "Machine \(index)", sessionName: Self.session(index),
                          transport: index == 0 ? .object(["kind": .string("local")]) : .object(["kind": .string("cloud"), "machine": .string("m\(index)")]),
                          lastSeenMs: 1_000, capabilities: ["profiles-v1"], migrated: true, icon: index % 3 == 0 ? "🚀" : nil)
        }
        store.applyPersonal(PersonalState(revision: 1, sessions: records, workspaces: Self.rows()))
        let sections = (0..<Self.machines).map { index in
            SidebarRowSection(kind: .machine(index == 0 ? SidebarMachine(id: .local, name: "This Mac", kind: .local)
                                                        : SidebarMachine(id: MachineID("m\(index)"), name: "Machine \(index)", kind: .cloud)),
                              nodes: [])
        }
        var drawn: [SidebarRowSection] = []
        let passMs = Self.time { drawn = services.machines.withMachineIcons(sections) }
        print("FLEET-BENCH withMachineIcons machines=\(Self.machines) pass_ms=\(String(format: "%.3f", passMs)) index_builds=\(store.personal.sessionIDsByKeyBuilds)")
        #expect(drawn.count == Self.machines)
        #expect(store.personal.sessionIDsByKeyBuilds == 1, "the machine-id index is built once, not per header or per pass")
    }
}
