import AppKit
@testable import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Observation
import Testing

/// STREAMING CHURN 1500 (large-session bench, 2026-12-07): with 200 mock chats taking turns in a session of 1,500
/// workspaces and nobody touching the app, the main thread stalled more after the scaling fixes than before them.
///
/// This replays what ONE chat turn sends the app, for K turns over 200 chats, in a whole window of W workspaces, and
/// counts what each step costs on the main thread. Counts, never times (the times printed beside them rank the
/// owners; no expectation reads one). A turn's steps, as acpmux's watch and the daemon deliver them:
///
/// 1. `start`: the watch's `turn_started` / `status` rows (`AgentTurnStateStore.apply`, `AgentLaneStore.set`), and
///    the daemon's `tab-changed` that clears the chat tab's ring when the last turn left one.
/// 2. `usage`: the watch's `usage_stats` row (the chat's detail and its lane's step; no state changes).
/// 3. `end`: the watch's `turn_end` / `status` rows (the chat is done and unread).
/// 4. `ring`: the daemon's `notification` and the tab's ring. A daemon since cmux#76522 sends the ring as the
///    tab's `tab-changed` (``Daemon/deltas``); one before it sent `tree-changed`, which the store answers with a
///    whole snapshot (``Daemon/snapshots``).
///
/// and `tick`: the bench's own `debug.scale_fixture {tick}` (a write of the whole lane map), once per turn.
///
/// Per step it reports: the observation trackings the write woke (``ObservationWakes``, by site), the main-thread
/// tasks that then ran (the app's `MainFrameBudget` owners: the same owners the bench's `main_task` lists), the
/// items the woken observers visited (``ObservationWork``), the sidebar's work counters (`debug.sidebar_perf`) and
/// the control snapshot's topology builds.
@MainActor @Suite(.serialized)
struct StreamedTurnCostTests {
    static let host = "install:streamed-turn"
    /// The chats that take turns: workspaces 1...200 hold one each. One more workspace, the last, is the shown one.
    static let chats = 200
    static let turns = 20

    enum Daemon: String { case deltas, snapshots }

    static func key(_ workspace: Int) -> String { "turn-ws-\(workspace)" }
    static func session(_ workspace: Int) -> String { "s-\(workspace)" }
    static func chatSurface(_ workspace: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(2 * workspace)) }

    /// `count` workspaces and the shown one. `rings`: the unread notification of a workspace's chat tab.
    static func tree(_ count: Int, rings: [Int: UInt64] = [:]) -> DaemonTree {
        var tree = DaemonTree(registryID: "s-local", workspaces: (1...(count + 1)).map { workspace in
            let terminal = TabSnapshot(surface: SurfaceID(rawValue: UInt64(2 * workspace - 1)),
                                       tabResourceID: ResourceID(rawValue: "tab_\(workspace)_t"), kind: .pty, title: "zsh",
                                       cwd: "/tmp/turn/\(workspace)")
            var tabs = [terminal]
            if workspace <= chats { tabs.append(chat(workspace, ring: rings[workspace])) }
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), resourceID: ResourceID(rawValue: "pane_\(workspace)"), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "workspace \(workspace)", screens: [screen])
        })
        tree.personal = PersonalState(workspaces: (1...(count + 1)).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1)
        })
        return tree
    }

    static func chat(_ workspace: Int, ring: UInt64?) -> TabSnapshot {
        var chat = TabSnapshot(surface: chatSurface(workspace), tabResourceID: ResourceID(rawValue: "tab_\(workspace)_c"),
                               kind: .conversation, title: "about:blank", browserRenderer: "frontend")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session(workspace), harness: "codex"))
        if let ring { chat.notification = TabNotification(notification: NotificationID(rawValue: ring), unread: true) }
        return chat
    }

    static func lane(_ workspace: Int, _ state: AgentActivityLane.State, step: String? = nil, unread: Bool = false) -> AgentActivityLane {
        AgentActivityLane(id: session(workspace), name: session(workspace), title: "chat \(workspace)", peer: nil, parent: nil, state: state,
                          since: nil, error: nil, harness: "codex", step: step, unread: unread)
    }

    static func notification(_ id: UInt64, workspace: Int) throws -> DaemonNotification {
        let json = #"{"notification":\#(id),"title":"chat \#(workspace) finished","body":"done","level":"info","surface":\#(chatSurface(workspace).rawValue),"source":"agent","desktop":true}"#
        return try JSONDecoder().decode(DaemonNotification.self, from: Data(json.utf8))
    }

    @MainActor final class Rig {
        let services: AppServices
        let controller: WindowController
        let publisher: ControlSnapshotPublisher
        let frames: ControlSnapshotSequenceTests.ManualFrames
        let count: Int
        var rings: [Int: UInt64] = [:]
        var sequence: UInt64 = 0
        var store: DaemonStore { services.daemon.store }
        var budget: MainFrameBudget { services.mainWork.budget }

        init(services: AppServices, controller: WindowController, publisher: ControlSnapshotPublisher,
             frames: ControlSnapshotSequenceTests.ManualFrames, count: Int) {
            (self.services, self.controller, self.publisher, self.frames, self.count) = (services, controller, publisher, frames, count)
        }

        func envelope(_ event: DaemonEvent) -> DaemonEventEnvelope {
            sequence += 1
            return DaemonEventEnvelope(sequence: sequence, event: event)
        }

        func ringDelta(_ workspace: Int) -> DaemonEvent {
            .tabChanged(TabDelta(workspace: WorkspaceHandle(rawValue: UInt64(workspace)), screen: ScreenID(rawValue: UInt64(workspace)),
                                 pane: PaneID(rawValue: UInt64(workspace)), surface: StreamedTurnCostTests.chatSurface(workspace), index: 1,
                                 entity: StreamedTurnCostTests.chat(workspace, ring: rings[workspace])))
        }
    }

    static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    static func runs(_ rig: Rig) -> Int { rig.budget.ownerTimes.reduce(0) { $0 + $1.count } }

    /// Runs what a change queued (main-actor hops, the app scheduler's frame work, the control frames) until a
    /// whole pass runs no main-thread task.
    static func settle(_ rig: Rig) async {
        for _ in 0..<200 {
            let before = runs(rig)
            await drainMain()
            rig.services.mainWork.frameDidFire()
            if !rig.frames.isEmpty { rig.frames.fire() }
            await drainMain()
            try? await Task.sleep(for: .milliseconds(2))
            await drainMain()
            if rig.frames.isEmpty, runs(rig) == before { return }
        }
    }

    static func withRig<T>(_ count: Int, _ body: @MainActor (Rig) async throws -> T) async throws -> T {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        // As the app: every `ObservationStream` evaluation is a task of the budget, named by its site.
        services.mainWork.runsObservationEvaluations()
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["agent-session-tabs-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree(count))
        let tabs = services.agentTabs
        tabs.localHost = host
        tabs.holdsTabs = { _ in true }
        tabs.reachable = { _ in true }
        let turns = AgentTurnStateStore.shared, feeding = turns.localHost
        turns.localHost = host
        defer { turns.localHost = feeding }
        let lanes = services.agentLanes
        for workspace in 1...chats { lanes.set(session(workspace), lane(workspace, .idle)) }
        lanes.live = true
        for workspace in 1...chats {
            turns.apply(session: session(workspace), sessionName: "chat \(workspace)", state: nil, lastMessage: nil, muted: false,
                        title: "chat \(workspace)", detail: AgentChatDetail(model: "mock"))
        }
        let keys = [key(count + 1)] + (1...count).map(key)
        let controller = try #require(services.windows.openWindow(workspaces: keys, frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close(); services.closeWindowsForTest() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        try #require(controller.workspaceContent).contentView.layoutSubtreeIfNeeded()
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: ControlSnapshotSequenceTests.Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ControlSnapshotSequenceTests.ManualFrames()
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        defer { publisher.stop() }
        let rig = Rig(services: services, controller: controller, publisher: publisher, frames: frames, count: count)
        // The app's wiring after its first frame (`AppServices.startNonPaintServices`, `ChatsFeed.start`).
        services.attentionTabs.places.follow({ [weak services] in services?.linkPlaceWorkspaces() }, titles: .init(
            workspace: { [weak services] workspace in services?.shownWorkspaceName(workspace) ?? workspace.displayName },
            tabs: { [weak services] in services.map(SidebarBridge.tabTitle) ?? { $1.displayTitle } }))
        defer { services.attentionTabs.places.follow({ nil }, titles: .records) }
        SidebarSessionTreeFeed.shared.start(workspaces: { [weak services] in services?.machines.allWorkspaces.map { $0.0 } ?? [] }, localHost: host)
        services.windows.reconcileMembership()
        await settle(rig)
        await settle(rig)
        try #require(store.workspaces.count == count + 1, "fixture: \(store.workspaces.count) workspaces, not \(count + 1)")
        return try await body(rig)
    }

    /// What the steps of one kind cost, summed over the turns.
    struct Cost {
        var steps = 0
        /// Main-thread time inside the writes themselves (the store's own work and what runs inside a will-set).
        var writeMs = 0.0
        /// Main-thread time of everything the writes queued, until the app was quiet again (the tasks below and
        /// the work no task names).
        var settleMs = 0.0
        var wakes: [String: Int] = [:]
        /// The main-thread tasks that ran, by owner: runs, their own time, the longest one.
        var owners: [String: (runs: Int, ms: Double, maxMs: Double)] = [:]
        /// The same runs turn by turn: one entry per measured step, in turn order, each owner's runs in that step.
        var ownerRunsByTurn: [[String: Int]] = []
        var visited: [String: Int] = [:]
        var sidebar: [String: Int] = [:]
        var topologyBuilds = 0

        var runs: Int { owners.values.reduce(0) { $0 + $1.runs } }
        var taskMs: Double { owners.values.reduce(0) { $0 + $1.ms } }
    }

    static func measure(_ rig: Rig, work: ObservationWork, into cost: inout Cost, _ write: @MainActor () throws -> Void) async rethrows {
        await settle(rig)
        rig.budget.resetStats()
        work.reset()
        _ = SidebarView.perfCounters(reset: true)
        let builds = rig.publisher.builds
        let wakes = ObservationWakes()
        let clock = ContinuousClock()
        let started = clock.now
        try ObservationWakes.$current.withValue(wakes) { try write() }
        let written = clock.now
        await settle(rig)
        let settled = clock.now
        cost.steps += 1
        cost.writeMs += Self.ms(written - started)
        // The settle's last pass ran nothing: its 2 ms wait is not the app's work.
        cost.settleMs += max(0, Self.ms(settled - written) - 2)
        for (site, count) in wakes.bySite { cost.wakes[site, default: 0] += count }
        var ran: [String: Int] = [:]
        for owner in rig.budget.ownerTimes where owner.count > 0 {
            var row = cost.owners[owner.owner] ?? (0, 0, 0)
            row.runs += owner.count
            row.ms += Double(owner.totalNanos) / 1_000_000
            row.maxMs = max(row.maxMs, Double(owner.maxNanos) / 1_000_000)
            cost.owners[owner.owner] = row
            ran[owner.owner, default: 0] += owner.count
        }
        cost.ownerRunsByTurn.append(ran)
        for (step, count) in work.byStep { cost.visited[step, default: 0] += count }
        for (counter, count) in SidebarView.perfCounters(reset: false) where count != 0 && !counter.hasSuffix("_ns") {
            cost.sidebar[counter, default: 0] += count
        }
        cost.topologyBuilds += rig.publisher.builds - builds
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    /// `turns` turns over the chats in a session of `count` workspaces, with the ring as `daemon` sends it.
    static func costs(_ count: Int, daemon: Daemon) async throws -> [String: Cost] {
        let work = ObservationWork()
        return try await ObservationWork.$current.withValue(work) {
            try await withRig(count) { rig in
                var costs: [String: Cost] = [:]
                let turnStates = AgentTurnStateStore.shared, lanes = rig.services.agentLanes
                // Each chat's first turn end leaves a ring; a chat's later turn start clears it. Two rounds over a
                // tenth of the chats, so half of the measured starts clear a ring.
                for turn in 0..<turns {
                    let workspace = 1 + (turn % (turns / 2)) * (chats / (turns / 2))
                    let name = session(workspace)
                    let hadRing = rig.rings[workspace] != nil
                    rig.rings[workspace] = nil
                    let cleared = tree(count, rings: rig.rings)
                    try await measure(rig, work: work, into: &costs["start", default: Cost()]) {
                        turnStates.apply(session: name, sessionName: "chat \(workspace)", state: .working, lastMessage: "prompt \(turn)", muted: false,
                                         title: "chat \(workspace)", detail: AgentChatDetail(model: "mock", turnStartedAtMs: UInt64(1_000 + turn), prompt: "prompt \(turn)"))
                        lanes.set(name, lane(workspace, .working))
                        guard hadRing else { return }
                        switch daemon {
                        case .deltas: _ = rig.store.apply(batch: [rig.envelope(rig.ringDelta(workspace))])
                        case .snapshots:
                            _ = rig.store.apply(batch: [rig.envelope(.treeChanged(transaction: nil))])
                            rig.store.apply(snapshot: cleared)
                        }
                    }
                    try await measure(rig, work: work, into: &costs["usage", default: Cost()]) {
                        turnStates.apply(session: name, sessionName: "chat \(workspace)", state: .working, lastMessage: "prompt \(turn)", muted: false,
                                         title: "chat \(workspace)", detail: AgentChatDetail(model: "mock", turnStartedAtMs: UInt64(1_000 + turn), prompt: "prompt \(turn)",
                                                                                              contextTokens: 1_000 + turn, contextWindow: 200_000))
                        lanes.set(name, lane(workspace, .working, step: "reading \(turn)"))
                    }
                    try await measure(rig, work: work, into: &costs["end", default: Cost()]) {
                        turnStates.apply(session: name, sessionName: "chat \(workspace)", state: .done, lastMessage: "answer \(turn)", muted: false,
                                         title: "chat \(workspace)", detail: AgentChatDetail(model: "mock", contextTokens: 1_000 + turn, contextWindow: 200_000))
                        lanes.set(name, lane(workspace, .idle, unread: true))
                    }
                    let id = UInt64(10_000 + turn)
                    rig.rings[workspace] = id
                    let rung = tree(count, rings: rig.rings)
                    let notice = try notification(id, workspace: workspace)
                    try await measure(rig, work: work, into: &costs["ring", default: Cost()]) {
                        switch daemon {
                        case .deltas: _ = rig.store.apply(batch: [rig.envelope(.notification(notice)), rig.envelope(rig.ringDelta(workspace))])
                        case .snapshots:
                            _ = rig.store.apply(batch: [rig.envelope(.notification(notice)), rig.envelope(.treeChanged(transaction: nil))])
                            rig.store.apply(snapshot: rung)
                        }
                    }
                    // The bench's tick: one lane's state flips in a write of the whole map.
                    let ticked = 1 + (workspace + 3) % chats
                    var all = lanes.lanes
                    all[session(ticked)] = lane(ticked, all[session(ticked)]?.state == .working ? .idle : .working)
                    try await measure(rig, work: work, into: &costs["tick", default: Cost()]) { lanes.lanes = all }
                    // A line per turn: the lane's hang watchdog reads the output.
                    print("streamed-turn W=\(count) daemon=\(daemon.rawValue) turn \(turn + 1) of \(turns)")
                }
                return costs
            }
        }
    }

    /// Every count of `cost`, one line per step kind (also when the test passes), then one line per owner, woken
    /// site, visiting step and sidebar counter.
    static func report(_ count: Int, _ daemon: Daemon, _ costs: [String: Cost]) {
        func each(_ value: Double) -> String { String(format: "%.2f", value / Double(turns)) }
        for step in ["start", "usage", "end", "ring", "tick"] {
            guard let cost = costs[step] else { continue }
            let tag = "streamed-turn W=\(count) daemon=\(daemon.rawValue) step=\(step)"
            print("\(tag) TOTAL per_turn: wakes=\(each(Double(cost.wakes.values.reduce(0, +)))) task_runs=\(each(Double(cost.runs))) "
                + "visited=\(each(Double(cost.visited.values.reduce(0, +)))) topology_builds=\(each(Double(cost.topologyBuilds))) "
                + "write_ms=\(each(cost.writeMs)) task_ms=\(each(cost.taskMs)) settle_ms=\(each(cost.settleMs))")
            for (owner, row) in cost.owners.sorted(by: { $0.value.ms > $1.value.ms }) {
                print("\(tag) owner=\(owner) runs_per_turn=\(each(Double(row.runs))) ms_per_turn=\(each(row.ms)) max_ms=\(String(format: "%.2f", row.maxMs))")
            }
            for (site, wakes) in cost.wakes.sorted(by: { $0.value > $1.value }) { print("\(tag) woke=\(site) per_turn=\(each(Double(wakes)))") }
            for (name, visits) in cost.visited.sorted(by: { $0.value > $1.value }) { print("\(tag) visited=\(name) per_turn=\(each(Double(visits)))") }
            for (counter, value) in cost.sidebar.sorted(by: { $0.key < $1.key }) { print("\(tag) sidebar=\(counter) per_turn=\(each(Double(value)))") }
        }
    }

    /// The turns in which `owner` ran a different number of times among the `large` session's workspaces than among
    /// the `small` one's. Turn N is the same chat in the same state at both sizes, so the turn's own work is the
    /// same number of runs turn for turn.
    static func turnsThatDiffer(_ owner: String, _ small: Cost, _ large: Cost) -> Int {
        (0..<max(small.ownerRunsByTurn.count, large.ownerRunsByTurn.count)).filter { turn in
            let few = turn < small.ownerRunsByTurn.count ? small.ownerRunsByTurn[turn][owner, default: 0] : 0
            let many = turn < large.ownerRunsByTurn.count ? large.ownerRunsByTurn[turn][owner, default: 0] : 0
            return few != many
        }.count
    }

    /// Whether `owner`'s runs differ between the two sizes as work of the turn does: in a quarter of the turns or
    /// more. The smallest regular share of the turns is a half (the starts that clear a ring); a timer of the app
    /// (a server update notice, a screen bar tick) falls into a turn or two, more of them the longer the run takes
    /// on a busy Mac, and into any turn. A sum over the turns cannot tell the two apart; the turns can.
    static func growsWithTheSession(_ owner: String, _ small: Cost, _ large: Cost) -> Bool {
        turnsThatDiffer(owner, small, large) * 4 >= turns
    }

    /// The owners' rule on made-up runs. A timer that fell twice into one turn of the larger run (what a loaded
    /// Mac showed: 0 runs among 200 workspaces, 2 among 2,000) is not the turn's work; a task that runs once more
    /// in every turn, or in every second one, is.
    @Test func aTimerInOneTurnIsNotTheTurnsWorkAndARunMoreInEveryTurnIs() {
        var (small, large) = (Cost(), Cost())
        for turn in 0..<Self.turns {
            small.ownerRunsByTurn.append(["pass": 1, "clears": 1])
            large.ownerRunsByTurn.append(["pass": 2, "clears": turn % 2 == 0 ? 2 : 1, "timer": turn == 7 ? 2 : 0])
        }
        #expect(Self.turnsThatDiffer("timer", small, large) == 1)
        #expect(!Self.growsWithTheSession("timer", small, large))
        #expect(Self.turnsThatDiffer("pass", small, large) == Self.turns)
        #expect(Self.growsWithTheSession("pass", small, large))
        #expect(Self.turnsThatDiffer("clears", small, large) == Self.turns / 2)
        #expect(Self.growsWithTheSession("clears", small, large))
        #expect(!Self.growsWithTheSession("pass", small, small))
    }

    /// The counts of one turn's steps, at both sizes: printed for the before/after table. The expectations are the
    /// rule: a step's wakes, task runs and visited items are the same among 2,000 workspaces as among 200.
    @Test(.timeLimit(.minutes(40)), arguments: [Daemon.deltas, Daemon.snapshots])
    func aStreamedTurnCostsAsMuchAmong2000WorkspacesAsAmong200(daemon: Daemon) async throws {
        let small = try await Self.costs(200, daemon: daemon)
        Self.report(200, daemon, small)
        let large = try await Self.costs(2_000, daemon: daemon)
        Self.report(2_000, daemon, large)
        // A daemon that answers each ring with a snapshot walks the session by design (cmux#76522 ended it).
        guard daemon == .deltas else { return }
        for step in small.keys.sorted() {
            let (atSmall, atLarge) = (try #require(small[step]), try #require(large[step]))
            // Per woken site, over all the turns: the wakes are counted inside the write itself, where no timer runs.
            for site in Set(atSmall.wakes.keys).union(atLarge.wakes.keys).sorted() {
                let (few, many) = (atSmall.wakes[site, default: 0], atLarge.wakes[site, default: 0])
                #expect(abs(many - few) <= 1, "\(Self.turns) turns' \(step) woke \(site) \(few) times among 200 workspaces and \(many) among 2,000")
            }
            // Per task owner, turn by turn (`growsWithTheSession`): the sums over the turns also hold whatever timer of
            // the app fell into a measured step, and how many do depends on how long the run took.
            for owner in Set(atSmall.owners.keys).union(atLarge.owners.keys).sorted() {
                let (few, many) = (atSmall.owners[owner]?.runs ?? 0, atLarge.owners[owner]?.runs ?? 0)
                let differ = Self.turnsThatDiffer(owner, atSmall, atLarge)
                #expect(!Self.growsWithTheSession(owner, atSmall, atLarge),
                        "\(step) ran \(owner) \(few) times among 200 workspaces and \(many) among 2,000: \(differ) of \(Self.turns) turns differ")
            }
            let (visitedSmall, visitedLarge) = (atSmall.visited.values.reduce(0, +), atLarge.visited.values.reduce(0, +))
            #expect(visitedLarge == visitedSmall, "a turn's \(step) visited \(visitedSmall) items among 200 workspaces and \(visitedLarge) among 2,000")
        }
    }
}
