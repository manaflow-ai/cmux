import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextHistory
import Foundation
import Testing

/// Go Back / Go Forward (Opt-Cmd-, / Opt-Cmd-.) with workspace steps, the default: each step is a
/// workspace, and no open workspace is skipped. Lawrence 2026-12-07: "workspace focus has bugs like
/// i'm doing cmd opt ,. and i swear it's missing some".
///
/// A step is recorded with the tab its workspace last showed. Before this fix a step counted only
/// while that tab was open: once an agent or the CLI closed it, or a restore gave it a new id, Back
/// and Forward skipped the whole workspace. And a Back that landed in its workspace on another tab
/// was taken for a new place, which cut every Forward step.
@MainActor @Suite(.serialized)
struct WorkspaceTrailStepsTests {
    // MARK: The step rules (pure)

    static func place(_ workspace: String, _ tab: String) -> HistoryLocation {
        HistoryLocation(key: .init(machine: "m", tab: tab), window: "w1", workspace: workspace, pane: "p-\(workspace)",
                        content: .terminal, title: "\(workspace)/\(tab)")
    }

    /// Settles as the app records them, 10 s apart (no quick-pass coalescing).
    static func settle(_ places: [HistoryLocation], into trail: inout LocationTrail, from start: Int = 0) {
        for (step, place) in places.enumerated() {
            trail.record(place, at: Date(timeIntervalSince1970: TimeInterval((start + step) * 10)), scope: .workspaces)
        }
    }

    @Test func aBackThatLandsOnAnotherTabOfItsWorkspaceKeepsTheForwardSteps() {
        var trail = LocationTrail()
        Self.settle([Self.place("A", "a1"), Self.place("B", "b1"), Self.place("C", "c1")], into: &trail)
        let back = trail.back(scope: .window)
        #expect(back?.location.workspace == "B")
        // Workspace B shows b2: b1 closed, or B kept its own selection.
        trail.record(Self.place("B", "b2"), at: Date(timeIntervalSince1970: 100), scope: .workspaces)
        #expect(trail.entries.map(\.location.workspace) == ["A", "B", "C"], "the arrival in B was recorded as a new step")
        #expect(trail.current?.location.key.tab == "b2", "B's step remembers the tab it shows now")
        let forward = trail.forward(scope: .window)
        #expect(forward?.location.workspace == "C", "Forward lost C")
    }

    /// The rule Back, Forward and their menus use, and what History rows leave out (`shown:` the row itself).
    @Test func anOpenWorkspaceIsAStepOnlyFromAnotherItemWithWorkspaceSteps() {
        let a = Self.place("A", "a2")
        #expect(a.isOpenWorkspaceStep(scope: .workspaces, openOn: "m", shown: Self.place("B", "b1")))
        #expect(a.isOpenWorkspaceStep(scope: .workspaces, openOn: "m", shown: nil))
        #expect(!a.isOpenWorkspaceStep(scope: .workspaces, openOn: "m", shown: Self.place("A", "a1")), "the workspace shown now")
        #expect(!a.isOpenWorkspaceStep(scope: .workspaces, openOn: "m", shown: a), "a History row is its tab")
        #expect(!a.isOpenWorkspaceStep(scope: .workspaces, openOn: nil, shown: nil), "a closed workspace")
        #expect(!a.isOpenWorkspaceStep(scope: .workspaces, openOn: "other", shown: nil), "the workspace is on another machine")
        #expect(!a.isOpenWorkspaceStep(scope: .everything, openOn: "m", shown: nil), "every-focus steps are tabs")
    }

    // MARK: The app (a real window, real settles)

    /// Three workspaces in one window: A has tabs a1 and a2, B has b1, C has c1.
    private static func tree(aTabs: [Int] = [1, 2]) -> DaemonTree {
        func screen(_ id: UInt64, pane: UInt64, surfaces: [Int]) -> ScreenSnapshot {
            let tabs = surfaces.map { TabSnapshot(surface: SurfaceID(rawValue: UInt64($0)), title: "t\($0)") }
            let snapshot = PaneSnapshot(id: PaneID(rawValue: pane), tabs: tabs)
            return ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(snapshot.id), panes: [snapshot])
        }
        let spaces: [(String, UInt64, [Int])] = [("trail-a", 1, aTabs), ("trail-b", 2, [3]), ("trail-c", 3, [4])]
        var tree = DaemonTree(registryID: "s-local", workspaces: spaces.map { key, id, surfaces in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: key), name: key,
                              screens: [screen(id, pane: id, surfaces: surfaces)])
        })
        tree.personal = PersonalState(workspaces: spaces.enumerated().map { index, space in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: space.0), index: index)
        })
        return tree
    }

    private static func window() throws -> (AppServices, WindowController) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree())
        // A clock that moves 10 s per read: no settle is a quick pass.
        var tick = 0.0
        services.locationTrail.now = { tick += 10; return Date(timeIntervalSince1970: tick) }
        let controller = try #require(services.windows.openWindow(workspaces: ["trail-a", "trail-b", "trail-c"],
                                                                 frame: CGRect(x: 200, y: 200, width: 1100, height: 700)))
        return (services, controller)
    }

    private static func tab(_ surface: UInt64, _ services: AppServices) throws -> TabModel {
        try #require(services.locateTab(surface: SurfaceID(rawValue: surface)), "no tab for surface \(surface)")
    }

    private static func workspaceKey(_ controller: WindowController, _ services: AppServices) -> String? {
        controller.state.workspaceID.flatMap { id in services.machines.local.store.workspaces.first { $0.id == id }?.key?.rawValue }
    }

    /// Focuses the pane the window shows, as the key window's first responder does after a jump or a
    /// Back. The test window is never key, so a workspace switch alone settles no pane focus and the
    /// trail records nothing.
    private static func focusShownPane(_ controller: WindowController) async throws {
        func shown() -> WorkspaceContentController? {
            controller.workspaceContent.flatMap { $0.workspace.id == controller.state.workspaceID && !$0.panes.isEmpty ? $0 : nil }
        }
        for _ in 0..<300 where shown() == nil { try await Task.sleep(for: .milliseconds(10)) }
        let content = try #require(shown(), "the window never showed workspace \(controller.state.workspaceID ?? "-")")
        let pane = try #require(content.panes.values.first)
        PaneHandlers.focus(pane.layoutPaneID, in: content)
        for _ in 0..<300 where controller.focus.state.pane != pane.paneKey { try await Task.sleep(for: .milliseconds(10)) }
        try #require(controller.focus.state.pane == pane.paneKey, "pane \(pane.paneKey) never took focus")
    }

    /// Hands the window's settled focus to the trail, as the window's settle observer does, when the
    /// observer has not (it skips a settle whose key it already passed on), and says why a settle
    /// cannot be recorded.
    private static func settle(_ services: AppServices, _ controller: WindowController, force: Bool = false) -> String {
        let trail = services.locationTrail, state = controller.focus.state
        let location = trail.location(of: state, in: controller)
        if location != nil, force || location?.key != trail.trail.current?.location.key { trail.focusDidSettle(state, in: controller) }
        return "active \(services.windows.active === controller), shown \(controller.state.workspaceID ?? "-"), focus workspace "
            + "\(state.topology.workspace ?? "-") pane \(state.pane ?? "-") target \(state.target), location \(location?.key.tab ?? "nil")"
    }

    /// Shows tab `surface` the way a person's jump does, and waits until the trail recorded it.
    private static func visit(_ surface: UInt64, _ services: AppServices, _ controller: WindowController) async throws {
        let id = try tab(surface, services).id
        try #require(services.revealTab(id), "tab \(surface) could not be shown")
        try await focusShownPane(controller)
        for _ in 0..<100 where services.locationTrail.trail.current?.location.key.tab != id { try await Task.sleep(for: .milliseconds(10)) }
        let why = settle(services, controller)
        try #require(services.locationTrail.trail.current?.location.key.tab == id, "the trail never recorded tab \(surface): \(why)")
    }

    private static func press(_ action: ActionID, _ services: AppServices, _ controller: WindowController,
                              until key: String) async throws -> String? {
        _ = services.registry.perform(action, invocation: ActionInvocation(origin: .user))
        for _ in 0..<300 where workspaceKey(controller, services) != key { try await Task.sleep(for: .milliseconds(10)) }
        try await focusShownPane(controller)
        // The landing settle reaches the trail: the step is no longer pending.
        for _ in 0..<100 where services.locationTrail.trail.pending != nil { try await Task.sleep(for: .milliseconds(10)) }
        if services.locationTrail.trail.pending != nil { _ = settle(services, controller, force: true) }
        return workspaceKey(controller, services)
    }

    /// The sequence from the report: A (on a2), B, C; an agent closes a2; Back twice must reach A,
    /// then Forward twice must reach C again.
    @Test func anOpenWorkspaceWhoseTabClosedIsStillAStep() async throws {
        let (services, controller) = try Self.window()
        defer { controller.window?.close() }
        try await Self.visit(2, services, controller)
        try await Self.visit(3, services, controller)
        try await Self.visit(4, services, controller)
        #expect(services.locationTrail.trail.entries.map(\.location.key.tab) == [try Self.tab(2, services).id, try Self.tab(3, services).id,
                                                                                    try Self.tab(4, services).id])
        // An agent closes a2, the tab A's step remembers. A stays open with a1.
        services.machines.local.store.apply(snapshot: Self.tree(aTabs: [1]))
        #expect(services.locationTrail.canNavigate(.back))
        #expect(try await Self.press("focusHistoryBack", services, controller, until: "trail-b") == "trail-b")
        let atA = try await Self.press("focusHistoryBack", services, controller, until: "trail-a")
        #expect(atA == "trail-a", "Back skipped workspace A, whose last tab had closed")
        #expect(try await Self.press("focusHistoryForward", services, controller, until: "trail-b") == "trail-b")
        let atC = try await Self.press("focusHistoryForward", services, controller, until: "trail-c")
        #expect(atC == "trail-c", "Forward lost C after the Back into A")
    }
}
