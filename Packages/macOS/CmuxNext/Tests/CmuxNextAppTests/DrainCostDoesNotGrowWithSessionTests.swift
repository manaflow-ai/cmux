import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// plans/cmux-next/main-thread-scheduling.md G4: the daemon store's drain (`daemon.store.drain`, frame class,
/// unbudgeted, one batch) must cost what changed, never the session. In a session of 1,449 workspaces the hang
/// journal named the drain as the owner of main-thread stalls of 0.4 to 1.1 s (2026-12-06). Their stacks stood in two
/// writes that one apply makes once, each ending every tracking that had read a value the whole session shares:
///
/// - `CloudFrontedChats.rekey`, run for each created agent tab (`OverlayReports.send` > `AgentTabStore.tabCreated`):
///   `fronts.removeValue(forKey:)` of a key the dictionary does not hold is still a write of the observed fronts,
///   which every tab's title reads.
/// - `DaemonStore.publishTabListChange`: `tabListRevision` moves when any tab comes, goes or moves, and every lookup
///   of one tab by id read it.
///
/// Each case applies one daemon batch about K = 1 workspace through `DaemonStore.apply(batch:)` (what `drain` calls)
/// in a whole window of W workspaces, and counts the observation trackings the batch wakes (``ObservationWakes``).
/// The count at W = 2,000 must equal the count at W = 200. Counts, never times.
///
/// The sizes are this suite's own (not ``SessionFixtureSize``, whose two sizes are 60 and 826): the stress session
/// this was measured in had 1,451 workspaces, and the rule is checked a size below and a size above it.
@MainActor @Suite(.serialized)
struct DrainCostDoesNotGrowWithSessionTests {
    static let sizes = (small: 200, large: 2_000)

    static func key(_ workspace: Int) -> String { "drain-ws-\(workspace)" }
    /// Workspace `w` (1...) has one screen and one pane, both numbered `w`, with a terminal and an agent chat.
    static func surface(_ workspace: Int, _ index: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(workspace * 4 + index)) }

    static func tree(_ count: Int) -> DaemonTree {
        let snapshots = (1...count).map { workspace -> WorkspaceSnapshot in
            var chat = TabSnapshot(surface: surface(workspace, 1), kind: .conversation, title: "chat", browserRenderer: "frontend")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:test", session: nil, harness: nil))
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: [TabSnapshot(surface: surface(workspace, 0), title: "zsh"), chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                     name: "workspace \(workspace)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-local", workspaces: snapshots)
        tree.personal = PersonalState(workspaces: (1...count).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1)
        })
        return tree
    }

    static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// Runs `body` on a whole window (the app's real composition root, so every observer the app starts runs) that
    /// lists `count` workspaces and shows the last one; workspace 1 is hidden.
    static func withWindow<T>(_ count: Int, _ body: @MainActor (DaemonStore, WindowController) async throws -> T) async throws -> T {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree(count))
        let keys = [key(count)] + (1..<count).map(key)
        let controller = try #require(services.windows.openWindow(workspaces: keys, frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        let content = try #require(controller.workspaceContent)
        content.contentView.layoutSubtreeIfNeeded()
        await drainMain()
        try #require(store.workspaces.count == count, "fixture: \(store.workspaces.count) workspaces, not \(count)")
        return try await body(store, controller)
    }

    /// A daemon batch about hidden workspace 1 alone: a terminal tab opens in its pane.
    static func tabOpens(in count: Int) -> [DaemonEventEnvelope] {
        let surface = SurfaceID(rawValue: UInt64(count * 4 + 100))
        return [DaemonEventEnvelope(sequence: 1, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 1), pane: PaneID(rawValue: 1),
            surface: surface, index: 2, entity: TabSnapshot(surface: surface, title: "zsh"), clientTransactionID: nil)))]
    }

    /// Prints every site's count at both sizes (also when the test passes) and returns the sites that grew.
    static func compare(_ what: String, _ small: [String: Int], _ large: [String: Int]) -> [String] {
        for site in Set(small.keys).union(large.keys).sorted() {
            print("drain-cost \(what) \(site): W=\(sizes.small) \(small[site, default: 0]), W=\(sizes.large) \(large[site, default: 0])")
        }
        print("drain-cost \(what) total: W=\(sizes.small) \(small.values.reduce(0, +)), W=\(sizes.large) \(large.values.reduce(0, +))")
        return large.filter { $0.value > small[$0.key, default: 0] }
            .sorted { $0.value - small[$0.key, default: 0] > $1.value - small[$1.key, default: 0] }
            .map { "\($0.key) \(small[$0.key, default: 0]) -> \($0.value)" }
    }

    static func wakesOfATabOpening(_ count: Int) async throws -> [String: Int] {
        try await withWindow(count) { store, _ in
            let pane = try #require(store.pane(PaneID(rawValue: 1)))
            let before = pane.tabs.count
            let wakes = ObservationWakes()
            ObservationWakes.$current.withValue(wakes) { _ = store.apply(batch: tabOpens(in: count)) }
            try #require(pane.tabs.count == before + 1, "fixture: the batch added \(pane.tabs.count - before) tabs, not 1")
            return wakes.bySite
        }
    }

    /// A batch that adds one tab to one hidden workspace wakes as many observers among 2,000 workspaces as among 200:
    /// the readers of that workspace and of the tab lists as a whole (a few per window), never one per workspace.
    @Test(.timeLimit(.minutes(20)))
    func aTabThatOpensInOneWorkspaceWakesAsManyObserversAmong2000WorkspacesAsAmong200() async throws {
        let small = try await Self.wakesOfATabOpening(Self.sizes.small)
        let large = try await Self.wakesOfATabOpening(Self.sizes.large)
        let grew = Self.compare("tab-added", small, large)
        #expect(large.values.reduce(0, +) == small.values.reduce(0, +),
                "one tab-added batch woke \(small.values.reduce(0, +)) observers among \(Self.sizes.small) workspaces and \(large.values.reduce(0, +)) among \(Self.sizes.large); grew: \(grew)")
    }

    static func wakesOfACreatedAgentTab(_ count: Int) async throws -> (store: [String: Int], fronts: [String: Int]) {
        try await withWindow(count) { _, controller in
            let tabs = controller.services.agentTabs
            // What the store's report of a created agent tab runs (`onTabCreated` > `tabCreated` > `rekey`), for a
            // provisional tab that fronts no Cloud chat, as almost every tab.
            let whole = ObservationWakes()
            ObservationWakes.$current.withValue(whole) { tabs.rekey("pending_tab_drain_cost", to: "tab_drain_cost") }
            await drainMain()
            let fronts = ObservationWakes()
            ObservationWakes.$current.withValue(fronts) {
                tabs.frontedChats.rekey(AgentTabKey(machine: "local", key: "pending_tab_drain_cost_2"), to: AgentTabKey(machine: "local", key: "tab_drain_cost_2"))
            }
            return (whole.bySite, fronts.bySite)
        }
    }

    /// The rename of a created agent tab that fronts no Cloud chat writes no front: it wakes no reader of the fronts
    /// (each tab's title), in any session size.
    @Test(.timeLimit(.minutes(20)))
    func theRenameOfACreatedAgentTabThatFrontsNothingWakesNoReaderOfTheFronts() async throws {
        let small = try await Self.wakesOfACreatedAgentTab(Self.sizes.small)
        let large = try await Self.wakesOfACreatedAgentTab(Self.sizes.large)
        let grew = Self.compare("agent-tab-created", small.store, large.store)
        _ = Self.compare("fronts-rekey", small.fronts, large.fronts)
        #expect(small.fronts.isEmpty && large.fronts.isEmpty,
                "a rename of a tab that fronts nothing woke readers of the fronts: \(small.fronts) among \(Self.sizes.small), \(large.fronts) among \(Self.sizes.large)")
        #expect(large.store.values.reduce(0, +) == small.store.values.reduce(0, +),
                "a created agent tab woke \(small.store.values.reduce(0, +)) observers among \(Self.sizes.small) workspaces and \(large.store.values.reduce(0, +)) among \(Self.sizes.large); grew: \(grew)")
    }
}
