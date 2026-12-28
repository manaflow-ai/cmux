import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDesignTokens
import CmuxNextHibernation
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Workspace warm-up (plans/cmux-next/workspace-prewarm-DESIGN.md), on a real window of a large session: a rest on a
/// sidebar row builds that workspace's view off screen so the click swaps it in (kind `prewarmed`, not `cold`); the
/// premounted views stay within the memory budget, a pressure warning lets them go, and a pointer that only sweeps
/// across the rows builds nothing.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspacePrewarmTests {
    private static let roomy = WorkspacePrewarmBudget(mounts: 2, contents: 4, neighborRadius: 1, attaches: 6)

    private static func id(_ number: Int, in store: DaemonStore) throws -> String {
        let key = WorkspaceKey(rawValue: LargeSessionWindowFixture.key(number))
        return try #require(store.workspaces.first { $0.key == key }, "fixture: no workspace \(number)").id
    }

    /// Waits for the warm-up's idle frame steps (test only: the app never waits on them).
    private static func until(_ what: String, seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline {
            await LargeSessionWindowFixture.drainMain()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "\(what) never happened")
    }

    @Test func aRestOnARowMountsItsViewAndTheClickSwapsItIn() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let target = try Self.id(3, in: store)
            try #require(controller.state.workspaceID != target && controller.parked[target] == nil, "fixture: the target is shown or parked already")

            controller.prewarm.intent(target, cause: "row")
            try await Self.until("the rested row's view is premounted") { controller.prewarm.views[target] != nil }
            let warmed = try #require(controller.prewarm.views[target])
            #expect(warmed.isParked, "a premounted view draws before its show")
            #expect(warmed.contentView.superview != nil, "the premounted view is not in the window, so the show would still mount it")

            controller.services.windows.show(workspaceID: target, in: controller.state, from: .thisWindow)
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.content === warmed, "the show built a new view instead of taking the premounted one")
            #expect(controller.prewarm.views.isEmpty, "the shown view is still counted as a warm-up")
            #expect(controller.prewarm.shownPrewarmed.last == target)
        }
    }

    @Test func premountedViewsStayWithinTheBudgetAndGoUnderPressure() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let rows = try [3, 4, 5].map { try Self.id($0, in: store) }
            for row in rows {
                controller.prewarm.intent(row, cause: "row")
                try await Self.until("row \(row) is premounted") { controller.prewarm.views[row] != nil }
            }
            #expect(Set(controller.prewarm.views.keys) == Set(rows.suffix(2)), "past the budget of 2 the oldest warm-up must go: \(controller.prewarm.views.keys.sorted())")

            controller.prewarm.pressureDidChange(.warning)
            #expect(controller.prewarm.views.isEmpty, "a pressure warning left \(controller.prewarm.views.count) premounted views")

            controller.prewarm.budgetOverride = WorkspacePrewarmBudget(pressure: .warning, lowPower: false, physicalBytes: 64 << 30)
            controller.prewarm.intent(rows[0], cause: "row")
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.views.isEmpty, "under a pressure warning a rest premounted a view")

            controller.prewarm.budgetOverride = WorkspacePrewarmBudget(pressure: .critical, lowPower: false, physicalBytes: 64 << 30)
            #expect(controller.prewarm.budget == .none, "critical pressure still warms")
        }
    }

    /// The warm-up's budget follows the app's level (`MemoryPressureEvents`, a source the test drives), read when a rest
    /// asks for it: the kernel's warning never reached the app as an event, yet the budget is the warning one and a rest
    /// mounts nothing; the level back at normal (again no event) gives the full budget, and the next rest mounts its view.
    @Test func theBudgetAsksTheAppsLevel() async throws {
        _ = NSApplication.shared
        let source = ManualMemoryPressureSource()
        source.level = .warning
        let services = AppServices(environment: AppEnvironment.current([:]), memoryPressureSource: source)
        try await LargeSessionWindowFixture.withController(.large, services: services) { store, controller in
            let budget = { (level: MemoryPressureLevel) in // with the host's own footprint and heat brakes, as the app reads it
                WorkspacePrewarmBudget.live(pressure: level, lowPower: LowPowerMode.system.isEnabled)
            }
            #expect(controller.prewarm.budget == budget(.warning), "the budget did not read the warning: \(controller.prewarm.budget)")
            let target = try Self.id(3, in: store)
            controller.prewarm.intent(target, cause: "row")
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.views.isEmpty, "under a warning a rest premounted a view")

            source.level = .normal
            #expect(controller.prewarm.budget == budget(.normal), "the budget did not read normal again: \(controller.prewarm.budget)")
            guard controller.prewarm.budget.mounts > 0 else { return } // a hot or full host brakes premounts (``WorkspacePrewarmBudget/limited``)
            controller.prewarm.intent(target, cause: "row")
            try await Self.until("the rested row's view is premounted at normal") { controller.prewarm.views[target] != nil }
        }
    }

    /// While a top page (Home / Settings / Apps) covers the window, `state.workspaceID` still names
    /// the workspace parked behind it. Hovering that workspace's row must still resolve its shown
    /// tabs (for browser hover-wake and terminal attach-ahead) and let `WorkspacePrewarmer` warm or
    /// premount it so clicking back from the top page swaps in warm content.
    @Test func hoveringParkedWorkspaceFromTopPageWarmsTabsAndViews() async throws {
        try await LargeSessionWindowFixture.withController(.large) { _, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let parkedID = try #require(controller.state.workspaceID, "fixture: no initial workspace")

            // On the workspace itself, it is shown: neither hover tabs nor prewarm treat it as hidden.
            #expect(controller.prewarmHooks.shown() == parkedID)
            #expect(controller.shownTabsIfSelected(parkedID).isEmpty)

            // Open a top page over the workspace: `state.workspaceID` stays set, content is parked.
            controller.state.page = .page(.stats)
            try #require(controller.showTopPage(.page(.stats)), "fixture: stats top page did not show")
            #expect(controller.content == nil)
            #expect(controller.prewarmHooks.shown() == nil, "top page must not report the parked workspace as shown")
            #expect(!controller.shownTabsIfSelected(parkedID).isEmpty, "hovering the parked workspace from a top page must still report its tabs for hibernation wake and terminal attach-ahead")

            // If the parked view was released (pressure/hibernation) while on the top page, a hover
            // rest on its row premounts it and leaving the top page takes that premounted view.
            controller.parked.removeValue(forKey: parkedID)?.teardown()
            controller.prewarm.intent(parkedID, cause: "row")
            try await Self.until("parked workspace is premounted from top page") { controller.prewarm.views[parkedID] != nil }
            let warmed = try #require(controller.prewarm.views[parkedID])

            controller.leaveTopPage()
            await LargeSessionWindowFixture.drainMain()
            let tookWarmed = (controller.content === warmed)
            #expect(tookWarmed, "leaving the top page did not take the premounted view")
            #expect(controller.prewarm.shownPrewarmed.last == parkedID)
        }
    }

    /// Hovering an inactive screen tab must validate remembered selections against live tabs (never returning a
    /// stale closed tab id) and respect `zoomedPane` so attachment budget goes straight to the zoomed pane.
    @Test func screenHoverResolvesValidSelectionAndZoomedPane() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            let workspace = try #require(controller.content?.workspace, "fixture: no shown workspace")
            let liveScreen = try #require(workspace.screens.first { $0.isActive })
            let hiddenPane = PaneSnapshot(id: PaneID(rawValue: 901), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 9010), title: "hidden-shell")])
            let zoomedPane = PaneSnapshot(id: PaneID(rawValue: 902), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 9020), title: "zoomed-shell")])
            let inactiveScreen = ScreenSnapshot(id: ScreenID(rawValue: 900), active: false, activePane: zoomedPane.id, zoomedPane: zoomedPane.id,
                                                layout: .split(id: SplitID(rawValue: 900), resourceID: nil, direction: .right, ratio: 0.5,
                                                               a: .leaf(hiddenPane.id), b: .leaf(zoomedPane.id)),
                                                panes: [hiddenPane, zoomedPane])
            let activeSnapshot = ScreenSnapshot(id: liveScreen.handle, active: true, activePane: liveScreen.defaultPane,
                                                layout: liveScreen.layout, panes: liveScreen.panes.map { pane in
                                                    PaneSnapshot(id: pane.handle, tabs: pane.tabs.map { TabSnapshot(surface: $0.surface, title: "live-shell") })
                                                })
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: workspace.handle, key: workspace.key, name: workspace.name,
                                                                            screens: [activeSnapshot, inactiveScreen])]))
            let added = try #require(workspace.screens.first { $0.handle == inactiveScreen.id })
            let zoomedModel = try #require(added.panes.first { $0.handle == zoomedPane.id })
            let liveTabID = try #require(zoomedModel.tabs.first?.id)

            // Seed a stale remembered tab id (as if that tab was closed while on another screen).
            controller.state.selection.select("closed-tab-id", in: zoomedModel.id)

            let resolved = controller.prewarmHooks.screenTabs(added.id)
            #expect(resolved == [liveTabID], "expected only the zoomed pane's live fallback tab, got \(resolved)")

            // Switching client-local active screen to `added` (while daemon still marks `liveScreen.isActive == true`):
            // hovering back over `liveScreen` must return its tabs, while hovering the now-shown `added` returns empty.
            let content = try #require(controller.content)
            content.layoutModel.selectScreen(LayoutScreenID(added.id))
            #expect(controller.shownTabsIfScreenSelected(added.id).isEmpty, "client-active screen should not prewarm")
            #expect(!controller.shownTabsIfScreenSelected(liveScreen.id).isEmpty, "returning to daemon-active but client-inactive screen must still wake its tabs")
            content.layoutModel.selectScreen(LayoutScreenID(liveScreen.id))

            // An unzoomed screen with >8 panes must keep all panes in `screenTabs` so `attachAhead` applies the budget.
            let tenPanes = (0..<10).map { i in PaneSnapshot(id: PaneID(rawValue: 950 + UInt64(i)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 9500 + UInt64(i)), title: "shell-\(i)")]) }
            let tenLayout = tenPanes.dropFirst().reduce(LayoutNode.leaf(tenPanes[0].id)) { acc, pane in
                .split(id: SplitID(rawValue: pane.id.rawValue), resourceID: nil, direction: .right, ratio: 0.5, a: acc, b: .leaf(pane.id))
            }
            let wideScreen = ScreenSnapshot(id: ScreenID(rawValue: 950), active: false, activePane: tenPanes[0].id, layout: tenLayout, panes: tenPanes)
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: workspace.handle, key: workspace.key, name: workspace.name,
                                                                            screens: [activeSnapshot, wideScreen])]))
            let wideAdded = try #require(workspace.screens.first { $0.handle == wideScreen.id })
            #expect(controller.prewarmHooks.screenTabs(wideAdded.id).count == 10, "screenTabs must not truncate >8 panes before attachAhead filters")
        }
    }

    /// Hovering a tab row in the sidebar must forward to `BrowserHibernation.noteHover` (just like pane strip hover)
    /// so frozen/hibernated browser tabs wake ahead of click, and leaving the row cancels the dwell.
    @Test func sidebarTabHoverForwardsToBrowserHibernation() async throws {
        try await LargeSessionWindowFixture.withController(.large) { _, controller in
            let hibernation = try #require(controller.services.cache.hibernation, "fixture: no hibernation controller")
            var setting = hibernation.setting
            setting.wakesOnHover = true
            hibernation.apply(setting)

            let clock = ManualClock()
            let start = ContinuousClock.now
            var received: [HoverWakeTarget] = []
            hibernation.tabHover = HoverWakeGate(owner: "TestSidebarBrowserHover", clock: clock,
                                                 now: { start + clock.now.offset }) { target in
                received.append(target)
            }

            let targetTab = "sidebar-browser-tab-1"
            controller.sidebar.container.sidebarView.onHoverTab?(CmuxNextSidebar.TabID(targetTab))
            try await clock.waitForSleeper()
            clock.advance(by: HoverWakeIntent.dwell)
            try await Self.until("sidebar tab hover delivers to BrowserHibernation") { received == [.tab(targetTab)] }

            // Leaving the row before dwell expires must cancel any pending hover wake.
            received.removeAll()
            controller.sidebar.container.sidebarView.onHoverTab?(CmuxNextSidebar.TabID("sidebar-browser-tab-2"))
            controller.sidebar.container.sidebarView.onHoverTab?(nil)
            clock.advance(by: HoverWakeIntent.dwell * 2)
            await LargeSessionWindowFixture.drainMain()
            #expect(received.isEmpty, "leaving sidebar tab row before dwell should cancel BrowserHibernation wake")
        }
    }

    @Test func aSweepAcrossTheRowsMountsNothing() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            for number in 2...12 { controller.prewarm.noteRow(try Self.id(number, in: store)) } // one turn: far under the dwell
            controller.prewarm.noteRow(nil)
            try await Task.sleep(for: HoverWakeIntent.dwell * 3)
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.views.isEmpty, "a sweep premounted \(controller.prewarm.views.keys.sorted())")
            #expect(controller.prewarm.counts["row"] == nil, "a sweep started an intent: \(controller.prewarm.counts)") // the shown workspace's own rest may count "step"
        }
    }

    @Test func theShownWorkspaceIsNeverWarmed() async throws {
        try await LargeSessionWindowFixture.withController(.large) { _, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let shown = try #require(controller.state.workspaceID)
            controller.prewarm.intent(shown, cause: "row")
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.views.isEmpty && controller.prewarm.counts["row"] == nil)
        }
    }

    @Test func neighborsAreTheNearestRowsAfterThenBefore() {
        let order = ["a", "b", "c", "d", "e"]
        #expect(WorkspacePrewarmBudget.neighbors(of: "c", in: order, radius: 1) == ["d", "b"])
        #expect(WorkspacePrewarmBudget.neighbors(of: "a", in: order, radius: 2) == ["b", "c"])
        #expect(WorkspacePrewarmBudget.neighbors(of: "z", in: order, radius: 1).isEmpty)
        #expect(WorkspacePrewarmBudget(pressure: .normal, lowPower: true, physicalBytes: 64 << 30).neighborRadius == 0)
        #expect(WorkspacePrewarmBudget(pressure: .normal, lowPower: false, physicalBytes: 8 << 30).mounts == 1)
    }

    @Test func theRowAheadIsOneFurtherTheWayAStepCame() {
        let order = ["a", "b", "c", "d", "e"]
        #expect(WorkspacePrewarmBudget.ahead(of: "c", from: "b", in: order) == "d", "a step down heads on down")
        #expect(WorkspacePrewarmBudget.ahead(of: "c", from: "d", in: order) == "b", "a step up heads on up")
        #expect(WorkspacePrewarmBudget.ahead(of: "e", from: "d", in: order) == nil, "past the list's end")
        #expect(WorkspacePrewarmBudget.ahead(of: "d", from: "a", in: order) == nil, "a jump has no direction")
        #expect(WorkspacePrewarmBudget.ahead(of: "c", from: nil, in: order) == nil)
    }
}
