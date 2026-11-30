import AppKit
import CmuxNextAgentActivity
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Testing

/// Leo, 2026-11-29: "man what the fuck is happening with cmux everything is lagging to absolute fucking bits". His
/// NIGHTLY (45a777e, 176 machines, 48 acpmux sessions) spent 236 of 247 main-thread samples in the sidebar rows pass
/// (`SidebarSameTurn.observe` -> `SidebarBridge.passSections`), which walks every machine's workspaces, woken by the
/// turn-state watch (`AgentTurnStateFeed.handle` -> `AgentLaneStore.set`). This drives one turn-state burst, 48
/// sessions x 10 lines (each line a turn-state record and a lane step, as the watch writes them), into a whole window
/// with `machines` remote machines, and measures what it costs the sidebar: the rows-pass runs (`sidebar.pass`
/// BenchSpans), their main-thread ms, and the observation wakes by site.
@MainActor @Suite(.serialized)
struct TurnStateBurstSidebarCostTests {
    static let sessions = 48, linesPerSession = 10, host = "install:turn-burst-test"

    struct Cost: CustomStringConvertible {
        var machines = 0, passes = 0, passMilliseconds = 0.0, burstMilliseconds = 0.0, sidebarWakes = 0, controlWakes = 0
        /// The rows pass's main-thread ms per second of the burst.
        var passMillisecondsPerSecond: Double { burstMilliseconds > 0 ? passMilliseconds * 1000 / burstMilliseconds : 0 }
        var bySite: [String: Int] = [:], laneSites: [String: Int] = [:], turnSites: [String: Int] = [:]
        var description: String {
            func top(_ sites: [String: Int]) -> String { sites.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " ") }
            return String(format: "TURNBURST machines=%d passes=%d pass_ms=%.1f pass_ms_per_s=%.1f burst_ms=%.1f sidebar_wakes=%d control_wakes=%d | lane writes woke: %@ | turn writes woke: %@",
                          machines, passes, passMilliseconds, passMillisecondsPerSecond, burstMilliseconds, sidebarWakes, controlWakes, top(laneSites), top(turnSites))
        }
    }

    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// The local session: one workspace per agent session, each with a terminal and the session's chat tab.
    private static func localTree() -> DaemonTree {
        let workspaces = (0..<sessions).map { index -> WorkspaceSnapshot in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: UInt64(index * 2 + 2)), kind: .conversation, title: "chat", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "burst-\(index)", harness: nil))
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(index + 1)),
                                    tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index * 2 + 1)), title: "zsh"), chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "burst-ws-\(index)"),
                                     name: "burst \(index)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-local", workspaces: workspaces)
        tree.personal = PersonalState(workspaces: (0..<sessions).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "burst-ws-\($0)"), index: $0)
        })
        return tree
    }

    /// A remote machine's session: two workspaces of one terminal.
    private static func remoteTree(_ machine: Int) -> DaemonTree {
        let workspaces = (0..<2).map { index -> WorkspaceSnapshot in
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(index + 1)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), title: "zsh")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "vm-\(machine)-ws-\(index)"),
                                     name: "vm \(machine) \(index)", screens: [screen])
        }
        return DaemonTree(registryID: "s-vm-\(machine)", workspaces: workspaces)
    }

    private static func lane(_ index: Int, line: Int) -> AgentActivityLane {
        AgentActivityLane(id: "burst-\(index)", name: "burst-\(index)", title: "burst \(index)", peer: nil, parent: nil, state: .working,
                          since: nil, error: nil, step: "line \(line)")
    }

    /// One burst at `machines` remote machines.
    static func cost(machines: Int) async throws -> Cost {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let (lanes, turns) = (AgentLaneStore.shared, AgentTurnStateStore.shared)
        let (hostBefore, agentHostBefore) = (turns.localHost, services.agentTabs.localHost)
        turns.localHost = host
        services.agentTabs.localHost = host
        defer {
            for index in 0..<sessions { lanes.set("burst-\(index)", nil); turns.sessionEnded("burst-\(index)") }
            turns.localHost = hostBefore
            services.agentTabs.localHost = agentHostBefore
        }
        for machine in 0..<machines {
            let destination = try SSHHost(destination: SSHDestination(parsing: "test@burst-\(machine).invalid")).named("Burst \(machine)")
            let remote = SSHMachineSession(host: destination, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-burst-unused-\(UUID().uuidString)")),
                                           environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(remote)
            remote.daemon.store.apply(snapshot: remoteTree(machine))
        }
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: localTree())
        for index in 0..<sessions {
            turns.apply(session: "burst-\(index)", state: .working, lastMessage: "start", muted: false, title: "burst \(index)", detail: nil)
            lanes.set("burst-\(index)", lane(index, line: 0))
        }
        let controller = try #require(services.windows.openWindow(workspaces: (0..<sessions).map { "burst-ws-\($0)" },
                                                                  frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        controller.workspaceContent?.contentView.layoutSubtreeIfNeeded()
        for _ in 0..<5 { await drainMain() }

        var cost = Cost(machines: machines)
        let (laneWakes, turnWakes) = (ObservationWakes(), ObservationWakes())
        BenchSpans.begin()
        let started = ContinuousClock.now
        // The watch drains its lines in batches (`MainActorLineBatch`): one round of every session per main-actor turn.
        for line in 1...linesPerSession {
            for index in 0..<sessions {
                ObservationWakes.$current.withValue(turnWakes) {
                    turns.apply(session: "burst-\(index)", state: .working, lastMessage: "line \(line)", muted: false, title: "burst \(index)", detail: nil)
                }
                ObservationWakes.$current.withValue(laneWakes) { lanes.set("burst-\(index)", lane(index, line: line)) }
            }
            await drainMain()
            try await Task.sleep(for: .milliseconds(50)) // a round every 50 ms: about 960 lines a second
        }
        try await Task.sleep(for: .milliseconds(200)) // a pass that waits out its frame runs inside the measure
        for _ in 0..<5 { await drainMain() }
        cost.burstMilliseconds = BenchSpans.ms(.now - started)
        let spans = BenchSpans.end().filter { $0.name == "sidebar.pass" }
        cost.passes = spans.count
        cost.passMilliseconds = spans.reduce(0) { $0 + $1.milliseconds }
        cost.laneSites = laneWakes.bySite
        cost.turnSites = turnWakes.bySite
        cost.bySite = laneWakes.bySite.merging(turnWakes.bySite, uniquingKeysWith: +)
        cost.sidebarWakes = cost.bySite.filter { $0.key.contains("SidebarBridge") }.values.reduce(0, +)
        cost.controlWakes = cost.bySite.filter { $0.key.contains("ControlSnapshotPublisher") }.values.reduce(0, +)
        return cost
    }

    /// The burst must not run the rows pass (a walk of every machine's workspaces) once per line, nor wake it more at
    /// 176 machines than at none: a session's step changes that session's row, never the list.
    @Test(.timeLimit(.minutes(4)))
    func aTurnStateBurstCostsTheSidebarNoWalkPerLine() async throws {
        let small = try await Self.cost(machines: 0)
        let large = try await Self.cost(machines: 176)
        print(small)
        print(large)
        #expect(large.sidebarWakes <= small.sidebarWakes, "the rows pass woke more at 176 machines: \(small) vs \(large)")
        #expect(large.passes <= Self.linesPerSession, "the rows pass ran \(large.passes) times for \(Self.linesPerSession) rounds of lines")
        #expect(large.controlWakes <= Self.linesPerSession, "the control publisher woke \(large.controlWakes) times")
    }
}
