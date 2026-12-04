import AppKit
@testable import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// A PAGE'S PUSH NAMES WHAT WENT STALE, NOT THE SESSION (2026-12-04: on a workspace switch, the flush of a chat page's
/// owed `linkPlaces` push walked every listed workspace of a session of about 1,200 to find the stale ones). The send
/// now names the stale workspaces by their marks, with no walk of the list, and only those whose places the page holds
/// (the first ``AgentPaneLinkPlaces/maximumPlaces``); the others stay stale.
///
/// Each run follows a store of `count` workspaces (5 places each: the workspace, its pane, 3 tabs) through the App's
/// path (`follow`), with one chat page that holds the list, hidden while the change happens and seen after it.
@Suite(.serialized)
@MainActor
struct AgentPaneLinkPlacesStaleNamingTests {
    static let small: UInt64 = 200
    static let large: UInt64 = 1_200

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// An app-wide value every workspace's name reads (as the shown name reads window selection and settings).
    @MainActor @Observable final class Shared { var suffix = "" }

    @MainActor final class Run {
        let store: DaemonStore
        let shared = Shared()
        let places = AgentPaneLinkPlaces()
        let view: AgentPaneView
        var named = 0
        var scripts: [String] = []
        var hidden = true
        var later: [@MainActor () -> Void] = []

        init(count: UInt64) throws {
            _ = NSApplication.shared
            let store = DaemonStore()
            _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
            store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
                let tabs = (0..<3).map { index in
                    TabSnapshot(surface: SurfaceID(rawValue: id * 10 + UInt64(index)), tabResourceID: ResourceID(rawValue: "tab_\(id)_\(index)"),
                                kind: .pty, title: "shell \(id).\(index)")
                }
                let pane = PaneSnapshot(id: PaneID(rawValue: id), resourceID: ResourceID(rawValue: "pane_\(id)"), tabs: tabs)
                let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
                return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, resourceID: ResourceID(rawValue: "ws_\(id)"),
                                         name: "w\(id)", screens: [screen])
            }))
            self.store = store
            view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: nil), source: .bundled(URL(filePath: "/dev/null"))))
        }

        /// Follows the store, waits for the whole list, and gives the page the list (hidden from here).
        func start(count: UInt64) async throws {
            let titles = AgentPaneLinkPlaces.Titles(workspace: { [unowned self] workspace in
                self.named += 1
                return workspace.displayName + self.shared.suffix
            }, tabs: { { _, tab in tab.displayTitle } })
            places.follow({ [store] in store.workspaces.map { ($0, host: nil) } }, titles: titles)
            try await until { self.places.places.count == min(Int(count) * 5, AgentPaneLinkPlaces.maximumPlaces) }
            view.evaluateScript = { [unowned self] in self.scripts.append($0) }
            view.shownPushes.isHidden = { [unowned self] _ in self.hidden }
            view.shownPushes.nextTurn = { [unowned self] in self.later.append($0) }
            places.push(to: view)
            try #require(scripts.contains { $0.contains("applyLinkPlaces?.(") }, "fixture: the page did not get the list")
        }

        /// Runs the owed push's flush (hidden: it waits for the page to show), after the change's hop owed it.
        func flushOwed() async throws {
            try await until { !self.later.isEmpty }
            let work = later
            later = []
            for item in work { item() }
        }

        func until(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            try #require(condition(), "fixture: timed out")
        }
    }

    /// What one change cost the page's send: the workspaces named, and the stale workspaces visited (no list walk).
    struct Cost: Equatable { var named: Int; var refreshed: Int; var relisted: Int }

    /// One tab's title changes while the page is hidden; the page shows and gets the new name.
    static func oneWorkspace(count: UInt64) async throws -> Cost {
        let run = try Run(count: count)
        try await run.start(count: count)
        run.named = 0
        run.scripts = []
        run.store.apply(.titleChanged(surface: 71, title: "renamed"))
        try await run.flushOwed()
        #expect(run.named == 0, "a hidden page's owed push named \(run.named) workspaces")
        #expect(run.scripts.isEmpty, "a hidden page got a push")
        run.hidden = false
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) { run.view.shownPushes.flush(run.view) }
        #expect(run.scripts.contains { $0.contains("applyLinkPlacesChanged") && $0.contains("renamed") },
                "the page that showed after the change did not get the new name: \(run.scripts.map { String($0.prefix(120)) })")
        return Cost(named: run.named, refreshed: work.byStep["AgentPaneLinkPlaces.refresh"] ?? 0,
                    relisted: work.byStep["AgentPaneLinkPlaces.relist"] ?? 0)
    }

    @Test(.timeLimit(.minutes(5)))
    func aChangeInOneWorkspaceNamesOneWorkspaceInASmallAndALargeSession() async throws {
        let small = try await Self.oneWorkspace(count: Self.small)
        let large = try await Self.oneWorkspace(count: Self.large)
        #expect(small == large, "one workspace's change cost \(small) with \(Self.small) workspaces and \(large) with \(Self.large)")
        #expect(large == Cost(named: 1, refreshed: 1, relisted: 0), "one workspace's change cost \(large)")
    }

    /// An app-wide write stales every workspace: the page's send names those whose places it holds, and leaves the
    /// others stale (past ``AgentPaneLinkPlaces/maximumPlaces``, no page holds their places).
    @Test(.timeLimit(.minutes(5)))
    func anAppWideChangeNamesOnlyTheWorkspacesThePageHolds() async throws {
        let run = try Run(count: Self.large)
        try await run.start(count: Self.large)
        run.named = 0
        run.scripts = []
        run.shared.suffix = " (renamed)"
        run.hidden = false
        try await run.flushOwed()
        let held = (AgentPaneLinkPlaces.maximumPlaces + 4) / 5
        #expect(run.named == held, "an app-wide change named \(run.named) workspaces; the page holds the places of \(held) of \(Self.large)")
        #expect(run.scripts.contains { $0.contains("w1 (renamed)") }, "the page did not get the new names")
        #expect(run.places.places.allSatisfy { $0.kind != .workspace || $0.title.hasSuffix(" (renamed)") },
                "a place the page holds kept its old name")
        #expect(run.named == held, "reading the list named \(run.named - held) workspaces no page holds")
    }
}
