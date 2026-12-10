import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// Cmd-W option 2a: a close's own turn takes its row out of the rows shown as one pending edit, the way a group's close
/// does, and runs no rows pass (the walk of every workspace the window lists) in that turn. The rows pass runs on its
/// own hop and confirms; the edit leaves at the first pass after the close ended. Counts only, no times.
@MainActor @Suite(.serialized) struct CmdWClosesItsRowWithoutARowsPassTests {
    typealias Fixture = LargeSessionWindowFixture

    /// The workspace ids the window's sidebar lists, in every section and group.
    static func listed(_ controller: WindowController) -> Set<String> {
        var ids: Set<String> = []
        for section in controller.sidebar.model.sections {
            for node in section.nodes {
                switch node {
                case let .workspace(ws): ids.insert(ws.id.rawValue)
                case let .group(group): ids.formUnion(group.workspaces.map(\.id.rawValue))
                case .item: break
                }
            }
        }
        return ids
    }

    /// The runs of a rows pass since the counters were last reset.
    static var rowsPasses: Int { SidebarView.perfCounters(reset: false)["rebuilds"] ?? 0 }

    /// Ends the close of `id` and waits for the rows pass that wakes (it settles the press's edit). That pass is paced
    /// (`SidebarSameTurn.Pacing`): the pass on the press's hop ran just before, so this one runs a frame later on a
    /// timer, which yields alone do not reach.
    static func endAndAwaitRowsPass(_ id: String, refused: Bool) async {
        let before = rowsPasses
        ClosingWorkspaces.shared.end(id, refused: refused, in: nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while rowsPasses == before, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        await Fixture.drainMain()
        #expect(rowsPasses > before, "no rows pass ran after the close ended")
    }

    /// Closes the shown workspace of a one-window session at the press; returns the closed id after checking the turn.
    static func pressClose(_ controller: WindowController) async throws -> String {
        controller.showWorkspace(requested: Fixture.key(2))
        await Fixture.drainMain()
        let shown = try #require(controller.state.workspaceID)
        try #require(listed(controller).contains(shown), "fixture: the sidebar does not list the shown workspace")
        _ = SidebarView.perfCounters(reset: true)
        let hidden = InstantClose.begin([shown], in: controller.state.id, windows: controller.services.windows)
        #expect(hidden == [shown], "the close hid \(hidden)")
        #expect(rowsPasses == 0, "the press's own turn ran \(rowsPasses) rows passes (option 2a: none)")
        #expect(!listed(controller).contains(shown), "the closed row is still listed at the end of the press's turn")
        #expect(controller.state.workspaceID != shown, "the window still shows the closed workspace")
        return shown
    }

    /// The press shows the row gone with no rows pass; the pass then runs on its hop, the close ends as the daemon's
    /// answer ends it, and the row stays gone with no edit left over.
    @Test(.timeLimit(.minutes(3)))
    func thePressTakesTheRowOutWithNoRowsPassAndThePassConfirmsIt() async throws {
        try await Fixture.withController(.large) { _, controller in
            let closed = try await Self.pressClose(controller)
            await Fixture.drainMain()
            #expect(!Self.listed(controller).contains(closed), "the rows pass after the press listed the closed row again")
            await Self.endAndAwaitRowsPass(closed, refused: false)
            #expect(controller.sidebar.rows.edits.pressedCloses.isEmpty, "the press's edit outlived the close")
        }
    }

    /// A refused close lists the row again: its press edit leaves at the pass after the refusal.
    @Test(.timeLimit(.minutes(3)))
    func aRefusedCloseListsTheRowAgain() async throws {
        try await Fixture.withController(.large) { _, controller in
            let closed = try await Self.pressClose(controller)
            await Fixture.drainMain()
            await Self.endAndAwaitRowsPass(closed, refused: true)
            #expect(Self.listed(controller).contains(closed), "a refused close left its row out")
            #expect(controller.sidebar.rows.edits.pressedCloses.isEmpty, "the press's edit outlived the refusal")
        }
    }
}
