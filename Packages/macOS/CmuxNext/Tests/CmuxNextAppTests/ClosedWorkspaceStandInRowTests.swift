import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// A workspace closed soon after it was made stayed listed in the sidebar. Its row was still its create's stand-in
/// (`PendingWorkspaceRows`: drawn for a workspace the window does not list yet). The close hid the workspace's own row
/// at the press (`InstantClose.begin`), the window then listed that workspace no longer, and the stand-in drew in its
/// place until the store let the workspace go, after the daemon's answer. With New Workspace pressed several times and
/// Close Tab held right after, under load, six closed workspaces stood listed, unselected, above the selected row.
///
/// The close's own turn leaves no row of the closed workspace, as for a workspace that has no stand-in.
///
/// Close Workspace with no target, pressed while the window's creates are outstanding, takes the newest of them
/// (`WorkspaceLanes.closeNewestCreate`) and its close waits in the window's lane behind the creates pressed before it.
/// Nothing hid the taken workspace meanwhile: after New Workspace pressed several times and Close Workspace as often,
/// the closed workspaces stood listed as plain rows above their group's header until the lane reached each of them.
/// The taken workspace leaves its window at the press too, and nothing of it stays hidden once its close has ended or
/// its create has ended without running.
///
/// `ClosingWorkspaces.shared` and `PendingWorkspaceRows.shared` are one each for the whole test process: each test
/// puts them back when it ends.
@MainActor @Suite(.serialized) struct ClosedWorkspaceStandInRowTests {
    typealias Fixture = LargeSessionWindowFixture

    /// The workspaces the window's sidebar lists.
    static func listed(_ controller: WindowController) -> [String] {
        controller.sidebar.model.sections.flatMap(\.workspaces).map(\.id.rawValue)
    }

    /// Holds a lane's turn until the test lets it end.
    @MainActor private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false
        var isWaiting: Bool { continuation != nil }

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor private final class Closed {
        var keys: [String] = []
    }

    @Test(.timeLimit(.minutes(5)))
    func aCloseAtThePressLeavesNoStandInOfTheClosedWorkspace() async throws {
        try await Fixture.withController(.large) { _, controller in
            await Fixture.drainMain()
            let window = controller.state.id, pending = PendingWorkspaceRows.shared
            let shown = try #require(controller.state.workspaceID)
            let section = controller.sidebar.model.sections.first { section in section.workspaces.contains { $0.id.rawValue == shown } }
            guard case let .machine(machine)? = section?.id else {
                Issue.record("fixture: the shown workspace is not listed under its machine: \(String(describing: section?.id))")
                return
            }
            // Its create's stand-in, as New Workspace adds one, still held when the close comes.
            pending.add(creating: shown, window: window, machine: machine, name: "workspace", opensPage: true, slot: nil, byDefault: nil)
            defer {
                pending.remove(shown)
                ClosingWorkspaces.shared.end(shown, refused: false, in: nil)
            }
            let held = pending.rows(in: window).map(\.id)
            try #require(held == [shown], "fixture: the stand-ins held are \(held)")
            let hidden = InstantClose.begin([shown], in: window, windows: controller.services.windows)
            try #require(hidden == [shown], "the close hid \(hidden)")
            let rows = Self.listed(controller), left = pending.rows(in: window).map(\.id)
            let stillListed = rows.contains(shown)
            #expect(!stillListed, "the closed workspace is still listed: its create's stand-in drew in its place")
            #expect(left.isEmpty, "the close left the stand-ins \(left)")
            #expect(controller.state.workspaceID != shown, "the window still shows the closed workspace")
        }
    }

    /// The create of the workspace the window shows is in flight (New Workspace shows its workspace before the daemon
    /// has made it). Close Workspace takes it: its row leaves in the turn of the press and the window shows another
    /// workspace. Its close runs once the create has ended; this one closes nothing, as a close the daemon refuses,
    /// so the workspace is listed again.
    @Test(.timeLimit(.minutes(5)))
    func aCloseThatTakesACreateInFlightHidesItsWorkspaceUntilItsCloseEnds() async throws {
        try await Fixture.withController(.large) { _, controller in
            await Fixture.drainMain()
            let services = controller.services, window = controller.state.id
            let shown = try #require(controller.state.workspaceID)
            let actsHere = services.windows.active === controller
            try #require(actsHere, "fixture: Close Workspace would act in another window")
            let gate = Gate(), closed = Closed()
            let create = Task { @MainActor in
                try await WorkspaceLanes.shared.create(WorkspaceKey(rawValue: shown), window: window, close: { closed.keys.append($0) }, settle: { { false } }) {
                    await gate.wait()
                    return shown
                }
            }
            defer {
                gate.open()
                ClosingWorkspaces.shared.end(shown, refused: false, in: nil)
            }
            while !gate.isWaiting { await Task.yield() }
            let ran = services.registry.perform("closeWorkspace")
            // The turn of the press.
            let hidden = ClosingWorkspaces.shared.ids.contains(shown), stillListed = Self.listed(controller).contains(shown)
            try #require(ran, "fixture: Close Workspace did not run")
            #expect(hidden, "the workspace of the create the close took is not hidden as a closing one")
            #expect(!stillListed, "the workspace of the create the close took is still listed after the press")
            #expect(controller.state.workspaceID != shown, "the window still shows the workspace the close took")
            #expect(closed.keys.isEmpty, "its close ran before its create ended: \(closed.keys)")
            gate.open()
            _ = try await create.value
            #expect(closed.keys == [shown], "the closes of the taken create: \(closed.keys)")
            for _ in 0..<50 where ClosingWorkspaces.shared.ids.contains(shown) { await Fixture.drainMain() }
            let leftHidden = ClosingWorkspaces.shared.ids.contains(shown)
            #expect(!leftHidden, "the workspace stayed hidden after its close had ended")
            controller.sidebar.sameTurn.syncNow(rows: true)
            let listedAgain = Self.listed(controller).contains(shown)
            #expect(listedAgain, "the workspace that its close did not close is not listed again")
        }
    }

    /// The window's lane is busy, so the create of the workspace the window shows has not started when Close
    /// Workspace takes it: it never runs. Its row leaves in the turn of the press, and the end of the create, as the
    /// app ends one that was cancelled or failed (`WindowManager.forgetCreate`), leaves nothing hidden.
    @Test(.timeLimit(.minutes(5)))
    func aTakenCreateThatNeverRunsLeavesNothingHidden() async throws {
        try await Fixture.withController(.large) { _, controller in
            await Fixture.drainMain()
            let services = controller.services, window = controller.state.id
            let shown = try #require(controller.state.workspaceID)
            let actsHere = services.windows.active === controller
            try #require(actsHere, "fixture: Close Workspace would act in another window")
            let gate = Gate()
            WorkspaceLanes.shared.run(in: window) {
                await gate.wait()
                return nil
            }
            let create = Task { @MainActor in
                try await WorkspaceLanes.shared.create(WorkspaceKey(rawValue: shown), window: window, close: { _ in }, settle: { { false } }) { shown }
            }
            defer {
                gate.open()
                ClosingWorkspaces.shared.end(shown, refused: false, in: nil)
            }
            while !gate.isWaiting || WorkspaceLanes.shared.outstandingCreates(in: window) < 1 { await Task.yield() }
            let ran = services.registry.perform("closeWorkspace")
            let hidden = ClosingWorkspaces.shared.ids.contains(shown), stillListed = Self.listed(controller).contains(shown)
            try #require(ran, "fixture: Close Workspace did not run")
            #expect(hidden, "the workspace of the create the close took is not hidden as a closing one")
            #expect(!stillListed, "the workspace of the create the close took is still listed after the press")
            gate.open()
            do {
                _ = try await create.value
                Issue.record("the create that the close took before it started ran")
            } catch is CancellationError {
                services.windows.forgetCreate(shown)
            }
            let leftHidden = ClosingWorkspaces.shared.ids.contains(shown)
            #expect(!leftHidden, "the workspace stayed hidden after its create ended without running")
        }
    }
}
