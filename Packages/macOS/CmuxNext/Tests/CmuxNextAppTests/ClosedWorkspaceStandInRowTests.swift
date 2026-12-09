import AppKit
@testable import CmuxNextApp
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
/// `ClosingWorkspaces.shared` and `PendingWorkspaceRows.shared` are one each for the whole test process: the test puts
/// both back when it ends.
@MainActor @Suite(.serialized) struct ClosedWorkspaceStandInRowTests {
    typealias Fixture = LargeSessionWindowFixture

    /// The workspaces the window's sidebar lists.
    static func listed(_ controller: WindowController) -> [String] {
        controller.sidebar.model.sections.flatMap(\.workspaces).map(\.id.rawValue)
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
}
