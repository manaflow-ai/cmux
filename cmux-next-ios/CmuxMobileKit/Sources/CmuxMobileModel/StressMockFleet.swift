// DEBUG and Demo builds only: the phone's own stress fleet.
#if DEBUG
import Foundation
import Observation

/// Seeds, drives and clears the phone's stress workspaces of Codex chats (``StressMockPlan``) in an
/// ``AppStore``: Settings > Developer > Stress while the `stress.mockAgents` switch is on, and the
/// launch environment `CMUX_MOBILE_STRESS_MOCK=N` (UI tests). Activity goes through
/// `updateWorkspaces(macID:rows:)`, the path a busy Mac's changes take. A paired phone's busy Mac
/// comes from `cmux dev stress-mock` on that Mac instead (the Mac's list replaces these rows).
/// The chats themselves come over acpmux's protocol from the stress peer (CmuxMobileLive
/// `StressCodexMac`), which is told of the rows through ``onSeed`` and reports a chat's turns
/// back through ``chatStatus(tabID:status:)``.
@MainActor
@Observable
public final class StressMockFleet {
    public static let shared = StressMockFleet()
    /// The switch that shows the Stress controls (Settings > Developer > Switches).
    public static let switchName = "stress.mockAgents"

    public private(set) var seeded = 0
    /// Turns started or finished a second, over all seeded chats (0 pauses).
    public private(set) var rate: Double = 4
    public private(set) var ticks = 0
    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private var driver: Task<Void, Never>?
    @ObservationIgnored private var rng = StressRandom(seed: 1)
    /// Told the rows each seed (the stress peer lists their chats), and nothing on clear.
    @ObservationIgnored public var onSeed: (@MainActor ([Workspace]) -> Void)?
    /// Tabs whose chat runs its own turns (open on screen): the random ticks leave them be.
    @ObservationIgnored public var chatDriven: Set<String> = []
    /// Codex tabs in each seeded workspace (`CMUX_MOBILE_STRESS_TABS`; 1: the list's one chat).
    @ObservationIgnored public var tabsEach = 1

    /// Whether the switch is on.
    public static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        DevSwitches.named(switchName)?.current(in: defaults) == "on"
    }

    /// Replaces any seeded rows with `count` new ones in `store`, then keeps them moving.
    public func seed(_ count: Int, groups: Int = 6, into store: AppStore, now: Date = Date()) {
        self.store = store
        let rows = StressMockPlan.workspaces(count: count, groups: groups, seed: UInt64(ticks) &+ 1, now: now, tabsEach: tabsEach)
        store.workspaces = store.workspaces.filter { !StressMockPlan.isSeeded($0.id) } + rows
        seeded = rows.count
        onSeed?(rows)
        restart()
    }

    /// Removes every seeded row and stops the activity.
    public func clear() {
        driver?.cancel()
        driver = nil
        if let store { store.workspaces = store.workspaces.filter { !StressMockPlan.isSeeded($0.id) } }
        seeded = 0
        chatDriven = []
        onSeed?([])
    }

    /// A seeded chat's turn started, stopped on an approval or ended (nil): its row says so, as a
    /// Mac's tree reports its agent.
    public func chatStatus(tabID: String, status: WorkspaceTab.AgentStatus?, now: Date = Date()) {
        guard let store, var row = store.workspaces.first(where: { ws in ws.tabStubs.contains { $0.id == tabID } }),
              let index = row.tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let was = row.tabs[index].agentStatus
        row.tabs[index].agentStatus = status
        row.tabs[index].waitingFor = status == .waiting ? .permission : nil
        row.isWorking = status == .working
        row.needsAttention = status == .waiting
        if was == .working, status == nil { row.hasUnread = true }
        row.lastActivityAt = now
        store.updateWorkspaces(macID: row.macID, rows: [row])
    }

    public func setRate(_ rate: Double) {
        self.rate = min(max(rate, 0), 100)
        restart()
    }

    /// One change: a random seeded row moves on (``StressMockPlan/tick``).
    public func step(now: Date = Date()) {
        guard let store else { return }
        let rows = store.workspaces.filter { ws in
            StressMockPlan.isSeeded(ws.id) && !ws.tabStubs.contains { chatDriven.contains($0.id) }
        }
        guard !rows.isEmpty else { return }
        let next = StressMockPlan.tick(rows[rng.below(rows.count)], rng: &rng, now: now)
        store.updateWorkspaces(macID: next.macID, rows: [next])
        ticks += 1
    }

    private func restart() {
        driver?.cancel()
        driver = nil
        guard seeded > 0, rate > 0 else { return }
        let gap = Duration.milliseconds(Int(1000 / rate))
        driver = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: gap) } catch { return }
                self?.step()
            }
        }
    }

    /// `CMUX_MOBILE_STRESS_MOCK=N` (and `CMUX_MOBILE_STRESS_MOCK_RATE`): seed at launch.
    public func seedFromEnvironment(into store: AppStore, _ environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let count = environment["CMUX_MOBILE_STRESS_MOCK"].flatMap(Int.init), count > 0 else { return }
        if let rate = environment["CMUX_MOBILE_STRESS_MOCK_RATE"].flatMap(Double.init) { self.rate = min(max(rate, 0), 100) }
        // `CMUX_MOBILE_STRESS_TABS=K`: K Codex tabs in each workspace (the chat open bench's pane of tabs).
        if let tabs = environment["CMUX_MOBILE_STRESS_TABS"].flatMap(Int.init) { tabsEach = min(max(tabs, 1), 12) }
        seed(count, into: store)
    }
}
#endif
