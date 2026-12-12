import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextLayout
import CmuxNextSidebar
import Foundation
import Testing

/// ACTION STAGES (2026-12-07): Close Workspace's handler took 13 ms at 30 workspaces and 107 ms at 1,500, about
/// 80 ms of it with no span; Cmd-N's `cmdN.intend` 1.8 ms and 28 ms. A sample of both in a window of 2,000 workspaces
/// put 54% of the close's turn and 86% of the intent in one closure of `WindowProfiles.shown`: every selection repair
/// (`WindowManager.repairSelections`: at a close's press, and in each membership reconcile, which Cmd-N's intent runs)
/// removed doubles from the list of the window's workspaces by comparing each one with every one before it. 200
/// workspaces: 19,900 compares; 2,000: 1,999,000. Only `keeping` can be listed twice, and no close or Cmd-N has one.
///
/// Counted, never timed (`WorkspaceCloseWork.memberCompares`, the window registry's `closeWork`): a close at the press and a new workspace that joins its
/// window compare no member with another, at 200 workspaces as at 2,000. A repair with `keeping` reads each list once.
@MainActor @Suite(.serialized)
struct SelectionRepairDoesNotCompareEveryPairTests {
    typealias Rig = DrainCostDoesNotGrowWithSessionTests
    static let sizes = [Rig.sizes.small, Rig.sizes.large]

    /// Close Workspace at the press (`InstantClose.begin`, what `closeWorkspace` runs in the key's turn) of the workspace the window shows.
    static func comparesOfAClose(_ count: Int) async throws -> Int {
        try await Rig.withWindow(count) { _, controller in
            let windows = controller.services.windows
            let shown = try #require(controller.state.workspaceID)
            _ = windows.registry.takeCloseWork()
            let hidden = InstantClose.begin([shown], in: controller.state.id, windows: windows)
            let work = windows.registry.takeCloseWork()
            ClosingWorkspaces.shared.end(shown, refused: false, in: nil)
            try #require(hidden == [shown], "fixture: the close hid \(hidden)")
            try #require(controller.state.workspaceID != shown, "fixture: the window still shows the closed workspace")
            try #require(work.repairedWindows == 1 && work.repairedIDs == count, "fixture: the close repaired no selection: \(work)")
            return work.memberCompares
        }
    }

    @Test(.timeLimit(.minutes(20)))
    func aCloseComparesNoMemberOfItsWindowWithAnother() async throws {
        var compares: [Int: Int] = [:]
        for count in Self.sizes { compares[count] = try await Self.comparesOfAClose(count) }
        print("selection-repair close: member compares \(compares.sorted { $0.key < $1.key }.map { "W=\($0.key) \($0.value)" }.joined(separator: ", "))")
        #expect(Set(compares.values).count == 1, "member compares per close grow with the session: \(compares)")
        #expect(compares.values.allSatisfy { $0 == 0 }, "a close without `keeping` compared members: \(compares)")
    }

    /// Cmd-N at the press: the stand-in joins the store's list with its window's claim, and the store's hook runs the
    /// membership reconcile, which files it in that window, selects it there and repairs the selection.
    static func comparesOfANewWorkspace(_ count: Int) async throws -> Int {
        try await Rig.withWindow(count) { store, controller in
            let windows = controller.services.windows
            windows.reconcileMembership() // installs the store's hook, as the app's restore does
            try #require(store.onWorkspaceListChanged != nil, "fixture: the window manager does not hear the store's list changes")
            let key = WorkspaceKey(rawValue: "selection-repair-new-\(count)"), transaction = ClientTransactionID.generate()
            windows.claimNew(workspaceID: key.rawValue, window: controller.state.id)
            _ = windows.registry.takeCloseWork()
            let tab = ProvisionalTab().terminal(TerminalID.generate(), cwd: nil)
            store.intend(.createWorkspace(provisional: ProvisionalWorkspace(key: key, name: "new", tab: tab), index: nil), transaction: transaction)
            let work = windows.registry.takeCloseWork()
            try #require(windows.registry.value.owner(of: key.rawValue) == controller.state.id, "fixture: the reconcile did not file the new workspace in its window")
            try #require(controller.state.workspaceID == key.rawValue, "fixture: the window did not select the new workspace")
            try #require(work.repairedWindows >= 1 && work.repairedIDs >= count, "fixture: the reconcile repaired no selection: \(work)")
            store.rejectIntent(transaction)
            windows.forgetCreate(key.rawValue)
            return work.memberCompares
        }
    }

    @Test(.timeLimit(.minutes(20)))
    func aNewWorkspacesReconcileComparesNoMemberOfItsWindowWithAnother() async throws {
        var compares: [Int: Int] = [:]
        for count in Self.sizes { compares[count] = try await Self.comparesOfANewWorkspace(count) }
        print("selection-repair Cmd-N: member compares \(compares.sorted { $0.key < $1.key }.map { "W=\($0.key) \($0.value)" }.joined(separator: ", "))")
        #expect(Set(compares.values).count == 1, "member compares per new workspace grow with the session: \(compares)")
        #expect(compares.values.allSatisfy { $0 == 0 }, "a new workspace's reconcile without `keeping` compared members: \(compares)")
    }

    /// `shown` lists what it listed before: the members as they are, `keeping` once (already listed: where it is),
    /// and a closing workspace left out. With `keeping`, each list is read once, not once per member.
    @Test(.timeLimit(.minutes(5)))
    func shownListsTheMembersAndKeepingOnce() async throws {
        try await Rig.withWindow(Rig.sizes.small) { _, controller in
            let machines = controller.services.machines, profile = controller.state.profileID, registry = controller.services.windows.registry
            let members = registry.members(of: controller.state.id)
            try #require(members.count == Rig.sizes.small && Set(members).count == members.count)
            @MainActor func shown(keeping: String? = nil) -> [String] { WindowProfiles.shown(members, profile: profile, machines: machines, registry: registry, keeping: keeping) }
            _ = registry.takeCloseWork()
            #expect(shown() == members)
            #expect(registry.takeCloseWork().memberCompares == 0)
            #expect(shown(keeping: members[7]) == members)
            #expect(shown(keeping: "not-a-member") == members)
            let compares = registry.takeCloseWork().memberCompares
            #expect(compares > 0 && compares <= 4 * members.count, "`keeping` compared \(compares) members of \(members.count)")
            let closing = members[3]
            try #require(ClosingWorkspaces.shared.begin(closing, among: members))
            defer { ClosingWorkspaces.shared.end(closing, refused: false, in: nil) }
            #expect(shown() == members.filter { $0 != closing })
            #expect(shown(keeping: closing) == members.filter { $0 != closing })
        }
    }

    /// The registry's rule on its own: `keeping` goes after the rows only when it is a member the room leaves out.
    @Test func keepingIsListedOnceAndOnlyWhenItIsAMember() {
        let registry = WindowRegistryStore()
        #expect(registry.rows(["a", "b"], of: ["a", "b", "c"], keeping: nil) == ["a", "b"])
        #expect(registry.rows(["a", "b"], of: ["a", "b", "c"], keeping: "c") == ["a", "b", "c"])
        #expect(registry.rows(["a", "b"], of: ["a", "b", "c"], keeping: "a") == ["a", "b"])
        #expect(registry.rows(["a", "b"], of: ["a", "b", "c"], keeping: "x") == ["a", "b"])
        #expect(registry.rows([], of: ["c"], keeping: "c") == ["c"])
    }
}
