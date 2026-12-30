import AppKit
import CmuxNextDaemon

extension WindowController {
    /// Shows top page `route` in the content area (TOP-SECTION-ITEMS-ARE-PAGES):
    /// the shown workspace parks and stays mounted, `state.workspaceID` stays,
    /// so selecting a workspace swaps it back in the same frame. One
    /// synchronous swap, like a workspace switch. False when no provider
    /// serves the route (the window then shows its workspace).
    @discardableResult
    func showTopPage(_ route: TopPageRoute) -> Bool {
        guard let view = topPages.view(for: route, in: self) else { return false }
        if root.content === view {
            topPages.noteShown(route)
            return true
        }
        parkContentForPage()
        root.show(view)
        topPages.noteShown(route)
        // Pages draw in the room theme (the window's own scope).
        themeScope.show(nil)
        root.titlebar.title = topPages.title(for: route)
        services.windows.recordSaver.stateDidChange(state)
        services.cloudContextDidChange()
        services.canvasContextDidChange()
        services.locationTrail.pageHistoryDidChange()
        return true
    }

    /// Shows the Home page in place of the store's home workspace (never a row: the Chief item stands for it). False: show `workspace`.
    func showsHomePage(instead workspace: WorkspaceModel) -> Bool {
        guard services.home.dock.isClassic, workspace.kind == "home" else { return false }
        if state.workspaceID != workspace.id { state.workspaceID = workspace.id }
        if state.page != .home { state.page = .home }
        return showTopPage(.home)
    }

    /// The content of the workspace this window names: the shown one, else
    /// the parked one under a top page (a tab opened behind the page lands
    /// there).
    var workspaceContent: WorkspaceContentController? {
        content ?? state.workspaceID.flatMap { parked[$0] }
    }

    /// Whether a page tab that a focused show opens here would be seen: the
    /// window shows (or can leave its top page for) a workspace with a pane,
    /// and Home does not stand for that workspace. A tab opened while Home
    /// stands for the home workspace lands in that hidden workspace and
    /// shows nothing (cx-cmge7), so such a show uses a top page instead.
    var holdsVisiblePageTab: Bool {
        guard let workspace = workspaceContent, !workspace.modelPanes.isEmpty else { return false }
        return !(services.home.dock.isClassic && workspace.workspace.kind == "home")
    }

    /// Leaving the top page shows a workspace, not classic Home's page again (`showWorkspace`, `showsHomePage`).
    var leavingShowsWorkspace: Bool {
        guard let id = state.workspaceID ?? services.windows.registry.members(of: state.id).first, let (workspace, _) = services.machines.workspace(id: id) else { return false }
        return !(services.home.dock.isClassic && workspace.kind == "home")
    }

    /// Leaves the top page for the window's workspace at once
    /// (SIDEBAR-SELECTION-ONE-MODEL: one selection, so showing something in
    /// the workspace selects it). True when a page was left.
    @discardableResult
    func leaveTopPage() -> Bool {
        guard state.page != nil else { return false }
        topPages.noteAllHidden()
        state.page = nil
        services.windows.recordSaver.stateDidChange(state)
        showWorkspace(requested: state.workspaceID)
        return true
    }

    /// Every content swap, a top page or a workspace: the titlebar's Back and
    /// Forward re-read the shown page's history. The sidebar never shows Back
    /// (Lawrence 2026-10-09); Go Back leaves a page for its workspace.
    func followContentChanges() {
        root.onContentChange = { [weak self] in self?.services.locationTrail.pageHistoryDidChange() }
        root.willHideWorkspace = { [weak self] in self?.services.previews.chats.willHide($0, chats: self?.services.madeAgentTabs?.views.entries.map { ($0.key.key, $0.value) } ?? []) }
        root.keepsVisible = { [weak self] view in self?.keepsWorkspaceViewVisible(view) ?? false }
        root.arrangedFrame = { [weak self] view in self?.arrangedFrame(of: view) } // a switch with a Dock open: no full-width frame
    }

    /// The top page this window shows, if any.
    var shownTopPage: TopPageRoute? {
        guard let route = state.page, let view = topPages.views[route], root.content === view else { return nil }
        return route
    }
}
