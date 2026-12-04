import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextHomeEngine
import CmuxNextLayout
import Foundation
import Testing

/// NEW WORKSPACE 1200: one added workspace ran `WindowManager.reconcileMembership` over the whole session. In a sample
/// of New Workspace, the selection repair's `WindowProfiles.shown` searched the window's list once for each member
/// (O(members²)), and `WindowHomes.closeSurplus` read the Home kind of every workspace of the window that got the new one.
///
/// The test opens one window of `count` one-terminal workspaces (`LargeSessionWindowFixture.withController(tree:keys:
/// services:_:)`), starts the membership observation as the app does after its restore (`observeMembership`), installs the
/// store's list hook (`reconcileMembership`), applies the daemon's `workspace-added` event and counts, in the event's own
/// turn and until the main actor is idle again:
///
/// - the wakes of the membership observations (`ObservationWakes`, sites in `WindowManager+Membership.swift`);
/// - the daemon order builds (`WindowRegistryStore.takeMembershipWork().orderBuilds`);
/// - the workspaces `closeSurplus` read (`WindowHomes.surplusReads`).
///
/// It requires the path under test: the new workspace is in the window, the others keep their order, and the window
/// shows the workspace it showed before. Each count must be the same at 200 and at 1,200 workspaces.
@MainActor @Suite(.serialized) struct WorkspaceAddMembershipCostTests {
    typealias Fixture = LargeSessionWindowFixture

    static let sizes = [200, 1_200]
    static let newKey = "membership-cost-new"
    static let membership = "CmuxNextApp/Windows/WindowManager+Membership.swift"

    struct Counts: Sendable, Equatable {
        var membershipWakes = 0
        var orderBuilds = 0
        var surplusReads = 0
    }

    private static var measured: [Int: Counts] = [:]

    static func key(_ workspace: Int) -> String { "membership-ws-\(workspace)" }

    /// One workspace: one screen, one pane, one terminal.
    private static func workspace(_ number: Int, key: String) -> WorkspaceSnapshot {
        let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(number)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(number)), title: "zsh")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(number)), layout: .leaf(pane.id), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(number)), key: WorkspaceKey(rawValue: key), name: "workspace \(number)", screens: [screen])
    }

    private static func tree(_ count: Int) -> DaemonTree {
        let workspaces = (1...count).map { workspace($0, key: key($0)) }
        var tree = DaemonTree(registryID: "s-local", workspaces: workspaces)
        tree.personal = PersonalState(workspaces: (1...count).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1)
        })
        return tree
    }

    static func counts(_ count: Int) async throws -> Counts {
        if let counts = measured[count] { return counts }
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        defer { services.windows.membershipObservation?.cancel(); services.closeWindowsForTest() }
        let keys = [key(count)] + (1..<count).map(key)
        let counts = try await Fixture.withController(tree: tree(count), keys: keys, services: services) { store, controller -> Counts in
            let windows = services.windows
            windows.observeMembership()
            windows.reconcileMembership()
            await Fixture.drainMain()
            try #require(store.onWorkspaceListChanged != nil, "fixture: the store has no list hook")
            let before = windows.registry.members(of: controller.state.id), shown = controller.state.workspaceID
            try #require(before.count == count, "fixture: the window lists \(before.count) workspaces, not \(count)")
            _ = windows.registry.takeMembershipWork()
            let reads = services.windowHomes.surplusReads
            let wakes = ObservationWakes()
            ObservationWakes.$current.withValue(wakes) {
                _ = store.apply(.workspaceAdded(WorkspaceDelta(workspace: WorkspaceHandle(rawValue: UInt64(count + 1)), index: count,
                                                              entity: workspace(count + 1, key: newKey), workspaceRevision: store.workspaceRevision + 1)))
            }
            await Fixture.drainMain()
            let work = windows.registry.takeMembershipWork()
            // The path under test ran: the new workspace joined the window at its end, and the window shows what it showed.
            try #require(services.machines.workspace(id: newKey) != nil, "fixture: the event added no workspace")
            let after = windows.registry.members(of: controller.state.id)
            try #require(after.contains(newKey), "the path under test did not run: the new workspace joined no window")
            #expect(after.filter { $0 != newKey } == before, "the order of the window's other workspaces changed")
            #expect(controller.state.workspaceID == shown, "the window's selection changed: \(shown ?? "nil") -> \(controller.state.workspaceID ?? "nil")")
            return Counts(membershipWakes: wakes.bySite.filter { $0.key.hasPrefix(membership) }.values.reduce(0, +),
                          orderBuilds: work.orderBuilds, surplusReads: services.windowHomes.surplusReads - reads)
        }
        measured[count] = counts
        print("WorkspaceAddMembershipCost \(count): membership wakes \(counts.membershipWakes), order builds \(counts.orderBuilds), surplus reads \(counts.surplusReads)")
        return counts
    }

    /// The membership observation wakes at most once for one added workspace, and the reconcile builds the daemon's
    /// order at most once.
    @Test(.timeLimit(.minutes(10)))
    func oneAddedWorkspaceWakesMembershipOnce() async throws {
        for size in Self.sizes {
            let counts = try await Self.counts(size)
            #expect(counts.membershipWakes <= 1, "one added workspace in \(size) woke the membership observations \(counts.membershipWakes) times")
            #expect(counts.orderBuilds <= 1, "one added workspace in \(size) built the daemon's order \(counts.orderBuilds) times")
        }
    }

    /// No count grows with the session: `closeSurplus` reads no workspace when no window Home this app made moved, and
    /// every other count is the same at 200 and 1,200 workspaces (it read every workspace of the window before).
    @Test(.timeLimit(.minutes(10)))
    func oneAddedWorkspaceCostsTheSameInALargerSession() async throws {
        let small = try await Self.counts(Self.sizes[0])
        let large = try await Self.counts(Self.sizes[1])
        #expect(large.surplusReads == 0, "one added workspace in \(Self.sizes[1]) made closeSurplus read \(large.surplusReads) workspaces")
        #expect(small == large, "the membership work grows with the session: \(small) at \(Self.sizes[0]), \(large) at \(Self.sizes[1])")
    }
}
