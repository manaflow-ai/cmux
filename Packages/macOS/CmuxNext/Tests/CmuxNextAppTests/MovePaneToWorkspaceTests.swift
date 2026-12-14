import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// Lawrence 2026-11-28: "we need move pane to workspace cmd shift p action thing". Move Pane to
/// Workspace… (`pane.moveToWorkspace`) runs its registered action (the path the palette, the CLI
/// `cmux pane move-to-workspace --workspace <ws>` and MCP share) against a same-tree cmux-tui
/// daemon: the pane arrives in the picked workspace as one pane with its tabs in order, each
/// terminal the same terminal (same id, same incarnation: never restarted); a workspace left with
/// no tab closes; a pane is never moved into its own workspace; and the palette's picker lists the
/// other workspaces, not the one the window shows.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .closesItsWindows)
struct MovePaneToWorkspaceTests {
    typealias Live = MoveToNewWindowTests.Live

    @Test func aPaneMovesToAnotherWorkspaceAsOnePaneWithItsTabsAlive() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let first = try MoveToNewWindowTests.firstPane(services)
            let source = try #require(services.daemon.store.workspace(containing: first.handle))
            let created = try await connection.newTab(in: first.handle)
            try await PinnedPageTests.until({ services.daemon.store.tab(surface: created.surface) != nil })
            #expect(services.registry.perform("splitRight", invocation: MoveToNewWindowTests.on(.pane, first.id)))
            try await PinnedPageTests.until({
                let panes = source.screens.flatMap(\.panes)
                return panes.count == 2 && panes.allSatisfy { $0.tabs.allSatisfy { !ProvisionalTab.isProvisional(surface: $0.surface) } }
            })
            let destination = try await MoveToNewWindowTests.newWorkspace(services)
            // The store can replace its models while the move runs (a new record of a moved tab, a resync), so each
            // check reads the workspaces again by id.
            @MainActor func panes(_ id: String) -> [PaneModel] { services.workspace(id: id)?.screens.flatMap(\.panes) ?? [] }
            let panesBefore = panes(destination.id).count
            let moving = first.tabs.map { Live($0, services) }
            #expect(moving.count == 2)
            try await Self.run(Self.move(first, to: destination), services)
            // Both tabs in one pane of the destination, in their strip order, beside what it had.
            try await PinnedPageTests.until({ panes(destination.id).contains { $0.tabs.map(\.id) == moving.map(\.tab) } }, report: {
                "destination panes \(panes(destination.id).map { $0.tabs.map(\.id) }); moving \(moving.map(\.tab)) now in \(moving.map { services.workspaceID(ofTab: $0.tab) ?? "none" })"
            })
            #expect(panes(destination.id).count == panesBefore + 1, "the pane did not arrive as its own pane")
            try Self.expectAlive(moving, services)
            // The split it left stays; the moved pane is gone from the source.
            try await PinnedPageTests.until({ panes(source.id).count == 1 }, report: { "source panes \(panes(source.id).count)" })
        }
    }

    /// The only pane of a workspace (not Home) moves too; the workspace it leaves empty closes,
    /// as a merge leaves it.
    @Test func aWorkspacesOnlyPaneMovesAndTheEmptiedWorkspaceCloses() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let source = try await MoveToNewWindowTests.newWorkspace(services)
            let destination = try await MoveToNewWindowTests.newWorkspace(services)
            // Its terminal is confirmed (a provisional tab has no daemon surface to move yet).
            @MainActor func panes() -> [PaneModel] { services.workspace(id: source.id)?.screens.flatMap(\.panes) ?? [] }
            try await PinnedPageTests.until({ panes().count == 1 && panes()[0].tabs.allSatisfy { !ProvisionalTab.isProvisional(surface: $0.surface) } },
                                            report: { "source panes \(panes().map { $0.tabs.map(\.id) })" })
            let pane = try #require(panes().first)
            let moving = pane.tabs.map { Live($0, services) }
            try await Self.run(Self.move(pane, to: destination), services)
            try await PinnedPageTests.until({ services.workspace(id: source.id) == nil }, report: {
                "the emptied workspace stayed open: panes \(panes().map { $0.tabs.map(\.id) }); moving \(moving.map(\.tab)) now in \(moving.map { services.workspaceID(ofTab: $0.tab) ?? "none" })"
            })
            try Self.expectAlive(moving, services)
            for entry in moving { #expect(services.workspaceID(ofTab: entry.tab) == destination.id) }
        }
    }

    @Test func aPaneIsNeverMovedIntoItsOwnWorkspace() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let workspace = try await MoveToNewWindowTests.newWorkspace(services)
            let pane = try #require(workspace.screens.first?.panes.first)
            var refusals: [String] = []
            services.registry.refusalObserver = { reason, _ in refusals.append(reason) }
            _ = services.registry.perform("pane.moveToWorkspace", invocation: Self.move(pane, to: workspace))
            #expect(refusals.contains(WorkspaceVerbStrings.paneAlreadyInWorkspace), "\(refusals)")
            #expect(services.workspace(id: workspace.id)?.screens.flatMap(\.panes).count == 1)
        }
    }

    /// The palette row asks for the workspace with the picker, which lists every workspace but the
    /// one the window shows (the focused pane's).
    @Test func thePaletteRowPicksAnyOtherWorkspace() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let descriptor = try #require(services.registry.descriptor(for: "pane.moveToWorkspace"))
            #expect(descriptor.surfacePlan.palette.isOffered)
            #expect(descriptor.targets == [.pane])
            let argument = try #require(descriptor.arguments.first)
            #expect(argument.name == "workspace")
            guard case .target(.workspace) = argument.kind else { Issue.record("the argument picks \(argument.kind)"); return }
            let first = try #require(services.windows.active?.state.workspaceID)
            let created = try await MoveToNewWindowTests.newWorkspace(services)
            // A new workspace shows in the window, so the one the window left is the other one.
            let shown = try #require(services.windows.active?.state.workspaceID)
            let other = shown == created.id ? first : created.id
            #expect(other != shown)
            let listed = PaletteSourcesBridge.targetSource(services).targets(of: .workspace, for: "pane.moveToWorkspace").map(\.id)
            #expect(listed.contains(other), "\(listed)")
            #expect(!listed.contains(shown), "the shown workspace is listed: \(listed)")
        }
    }

    // MARK: Helpers

    static func move(_ pane: PaneModel, to workspace: WorkspaceModel) -> ActionInvocation {
        ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.id),
                         arguments: ["workspace": .target(ActionTargetRef(kind: .workspace, id: workspace.id))], origin: .user)
    }

    /// Runs the move as the CLI does (its work awaited): it is offered, and the daemon took every step.
    static func run(_ invocation: ActionInvocation, _ services: AppServices, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var performed = false
        let work = services.registry.capturingWork { performed = services.registry.perform("pane.moveToWorkspace", invocation: invocation) }
        #expect(performed, sourceLocation: sourceLocation)
        for task in work {
            let failure = await task.value
            #expect(failure == nil, "the move failed: \(failure.map(String.init(describing:)) ?? "")", sourceLocation: sourceLocation)
        }
    }

    /// Every tab of `live` is still open with its terminal unchanged.
    static func expectAlive(_ live: [Live], _ services: AppServices, sourceLocation: SourceLocation = #_sourceLocation) throws {
        for entry in live {
            let tab = try #require(services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.id == entry.tab },
                                   "tab \(entry.tab) closed", sourceLocation: sourceLocation)
            #expect(tab.terminalID == entry.terminal, "\(entry.tab): a new terminal", sourceLocation: sourceLocation)
            #expect(tab.terminalIncarnation == entry.incarnation, "\(entry.tab): the terminal restarted", sourceLocation: sourceLocation)
        }
    }
}
