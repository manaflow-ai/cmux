import AppKit
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextWorkspaceRepair

// A sidebar workspace dropped on a pane of the shown workspace (Leo
// 2026-10-06): its tabs come in the way a tab drag would bring one. The
// pane's center takes them as tabs at the end of its strip; an edge, a
// column gap or a dock band makes the new pane and the rest of the tabs
// join it. The emptied workspace closes (`finishClosing`).
/// A workspace merge, run for the drag session that dropped it.
enum WorkspaceMerge {
    /// Moves every tab of `workspaceID` to `kind` in `window`: the first
    /// tab with the tab drag's own command, then the others into the pane
    /// it landed in, in workspace order. The workspace closes once empty.
    static func run(_ workspaceID: String, at kind: TabDropKind, into window: WindowController, drag: TabDragSession.Drag,
                    session: TabDragSession) {
        let services = session.services
        guard let source = services.workspace(id: workspaceID), let outcome = TabDragOutcome.workspaceMerge(kind) else { return }
        let tabs = source.screens.flatMap(\.panes).flatMap(\.tabs)
        guard let first = tabs.first, let daemon = services.machines.daemon(forWorkspace: workspaceID) else { return }
        // Into a workspace shown beside the focused one (`sidebar.multiView`): it is focused first, as a press does.
        if !drag.filesAway { window.focusDropTarget(outcome, atScreen: drag.point) }
        claimClosing(source, services: services)
        let transaction = ClientTransactionID.generate()
        session.executeTab(outcome, tab: first, dropWindow: window, drag: drag, transaction: transaction) { [weak session] ok in
            guard session != nil, ok else { return finishClosing(source, moved: false, services: services) }
            daemon.whenApplied(transaction) {
                moveRest(Array(tabs.dropFirst()), following: first, services: services) { moved in
                    finishClosing(source, moved: moved, services: services)
                }
            }
        }
    }

    /// The pane target of `window`'s layout under `point` for a workspace
    /// drag that may merge there, and the layout adapter showing it.
    static func hit(_ point: CGPoint, ids: [String], group: String?, window: WindowController,
                    layout: LayoutTabDropTarget, services: AppServices) -> TabDropProposal? {
        guard let id = ids.first, allowed(ids, group: group, into: window.content(atScreen: point)?.workspace, services: services),
              let proposal = layout.workspaceHitTest(screenPoint: point, workspaceID: id), TabDragOutcome.workspaceMerge(proposal.kind) != nil else { return nil }
        // Multi-view: a screen edge dock band places the workspace beside the shown one, not in a new dock of it.
        if SidebarTunables.multiViewOn, case .newDock = proposal.kind {
            layout.dropExited()
            return nil
        }
        return proposal
    }

    /// Whether `ids` may merge into `shown`, a workspace on screen: one
    /// workspace (any number of tabs, even one), not a fixed one, not the
    /// shown one, on the same machine.
    static func allowed(_ ids: [String], group: String?, into shown: WorkspaceModel?, services: AppServices) -> Bool {
        guard group == nil, ids.count == 1, let id = ids.first, let source = services.workspace(id: id),
              !staysPut(kind: source.kind), let shown, shown.id != id else { return false }
        return services.machines.daemon(forWorkspace: id) === services.machines.daemon(forWorkspace: shown.id)
    }

    /// Whether a workspace of `kind` never merges away (Lawrence
    /// 2026-10-05): the sidebar's top two never disappear. Home is the only
    /// one that is a workspace; the App Store is a page item, never dragged
    /// out of the sidebar. Its panes just do not highlight.
    static func staysPut(kind: String?) -> Bool {
        fixedKinds.contains(kind ?? "")
    }

    private static let fixedKinds: Set<String> = ["home"]

    /// Moves `tabs` one at a time to the end of the pane holding `anchor`, both by surface (a move into a new pane can give a tab a new record).
    static func moveRest(_ tabs: [TabModel], following anchor: TabModel, services: AppServices,
                         completion: @escaping @MainActor (Bool) -> Void) {
        guard let tab = tabs.first else { return completion(true) }
        let store = services.machines.daemon(forTab: tab).store
        guard let pane = store.pane(containing: anchor.surface) else { return completion(false) }
        TabMoves.move(store.tab(surface: tab.surface) ?? tab, to: pane, index: pane.tabs.count, services: services) { ok in
            guard ok else { return completion(false) }
            moveRest(Array(tabs.dropFirst()), following: anchor, services: services, completion: completion)
        }
    }

    /// A workspace a move empties is never refilled while its tabs move (a drag, a merge, Move Pane to Workspace…).
    static func claimClosing(_ workspace: WorkspaceModel, services: AppServices) {
        guard let key = workspace.key else { return }
        repair(for: workspace, services: services).beginClosing(key)
    }

    /// After the move settled: closes the source workspace when it really
    /// ended up empty (a same-workspace move, such as a new column, keeps
    /// the tab in it), else lets repairs apply again.
    static func finishClosing(_ workspace: WorkspaceModel, moved: Bool, services: AppServices) {
        guard let key = workspace.key else { return }
        let repair = repair(for: workspace, services: services)
        // A Dock emptied by a move stays on its empty Dock page, as Cmd-W leaves it (any mover: a merge, Move Pane to Workspace).
        let docked = services.windows.controllers.contains { $0.holdsDock(workspace.id) }
        guard moved, !docked, let current = services.workspace(id: workspace.id), current.screens.allSatisfy({ $0.panes.allSatisfy(\.tabs.isEmpty) }),
              let daemon = services.machines.daemon(forWorkspace: workspace.id) else {
            repair.endClosing(key)
            return
        }
        // No terminal to end: every tab moved out; a tab opened there since keeps it, and repairs apply again (cx-nsiyx).
        daemon.send("close-workspace", onFailure: { _ in repair.endClosing(key) }) { try await WorkspaceClose.close(key, terminals: [], on: $0, ifEmpty: true) }
    }

    private static func repair(for workspace: WorkspaceModel, services: AppServices) -> EmptyWorkspaceRepair {
        let machine = services.machines.daemon(forWorkspace: workspace.id)?.machineID
        return services.machines.emptyWorkspaceRepair(machine, local: services.emptyWorkspaces)
    }
}
