import CmuxNextActions
import CmuxNextAppCore
import CmuxNextDaemon
@testable import CmuxNextApp
@testable import CmuxNextSidebar
import Testing

/// Cmd-N tells its window's sidebar, at the press, which workspace is the person's (`SidebarModel.noteRequested`), so
/// the no-fade gate (`SidebarOwnRowWhole`) knows the row before the selection reaches it. Only that: the created rows,
/// their order and the selection are as before. A create nobody here asked for (the command line's) is not the person's.
/// On the real daemon and the app's launch window.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct CmdNNamesItsRowToTheSidebarTests {
    @Test func aPersonsCmdNRowIsTheirsAtThePressAndTheCommandLinesIsNot() async throws {
        let launched = try await RapidWorkspaceCreateTests.launch()
        let services = launched.services
        let window = try #require(services.windows.active?.state.id)
        let model = try #require(services.windows.controller(for: window)?.sidebar.model)

        _ = services.registry.perform("newTab", invocation: ActionInvocation(origin: .user))
        let pending = PendingWorkspaceRows.shared.rows(in: window).map(\.id)
        let mine = try #require(pending.last, "the person's Cmd-N left no pending row in its window")
        let theirsAtThePress = model.isPersonsOwnNewRow(WorkspaceID(mine), selected: false)
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { PendingWorkspaceRows.shared.rows(in: window).isEmpty }

        // Past the person's request window, a command line create is nobody's here.
        model.userIntentAt = nil
        let before = Set(services.daemon.store.workspaces.map(\.id))
        _ = services.registry.perform("newTab", invocation: ActionInvocation(origin: .cli))
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { services.daemon.store.workspaces.count > before.count }
        let made = services.daemon.store.workspaces.map(\.id).filter { !before.contains($0) }
        let cliIsTheirs = made.contains { model.isPersonsOwnNewRow(WorkspaceID($0), selected: false) }
        await launched.stop()

        #expect(theirsAtThePress, "the person's Cmd-N row is not theirs at the press: the gate waits for the selection")
        #expect(!cliIsTheirs, "the command line's new workspace counts as the person's")
    }
}
