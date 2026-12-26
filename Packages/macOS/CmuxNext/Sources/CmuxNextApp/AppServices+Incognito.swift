import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextSettings
import Foundation

extension AppServices {
    /// The workspace that holds tab `id` (the first machine's), or this very `tab` (a fork keeps ids, cmuxterm-hq#5338).
    /// Each store's tab index answers (a lookup per tab or row must not walk every tab of every
    /// workspace: space-switch-fast).
    func workspaceID(ofTab id: String) -> String? {
        for daemon in machines.daemons(for: .find) {
            let store = daemon.store
            if let tab = store.tab(id: id), let pane = store.pane(holding: tab), let workspace = store.workspace(containing: pane.handle) {
                return workspace.id
            }
        }
        return nil
    }
    func workspaceID(ofTab tab: TabModel) -> String? { locateTab(model: tab).flatMap { workspaceID(of: $0.1) } }

    /// The workspace that holds tab group `group`.
    func workspaceID(ofTabGroup group: TabGroupID) -> String? {
        for (workspace, _) in machines.allWorkspaces(for: .find)
        where workspace.screens.contains(where: { $0.panes.contains { $0.tabGroups.contains { $0.id == group } } }) {
            return workspace.id
        }
        return nil
    }

    /// The workspace that holds `pane`.
    func workspaceID(of pane: PaneModel) -> String? {
        daemon(for: pane).store.workspace(containing: pane.handle)?.id
    }

    /// True when moving `tab` into `pane` would cross between an incognito
    /// window and a normal one (user decision 2026-09-30: never).
    func crossesIncognito(_ tab: TabModel, to pane: PaneModel) -> Bool {
        windows.crossesIncognito(from: workspaceID(ofTab: tab), to: workspaceID(of: pane))
    }

    /// The active window when it is a normal one, else the most recent
    /// normal window: where a normal page's request without a window goes.
    func normalWindowForPageRequest() -> WindowController? {
        if let active = windows.active, !windows.isIncognito(window: active.state.id) { return active }
        let value = windows.registry.value
        return value.mostRecentOpen().flatMap { windows.controller(for: $0) }
    }

    /// An incognito request from a page ("Open Link in Incognito Window",
    /// New Incognito Window): a new tab in the source page's
    /// window when that is incognito, else a new incognito window.
    func openOffTheRecord(_ url: URL?, source: (any BrowserTab)?) {
        guard ChromeBrowserPolicy.incognitoMode(settings?.managedPolicy ?? [:]) != .disabled else { return }
        if let source, let key = cache.key(of: source), let (_, pane) = locateTabOnAnyMachine(key),
           let workspace = workspaceID(of: pane), windows.isIncognito(workspace: workspace),
           let controller = paneController(for: pane) {
            controller.newBrowserTab(url: url, background: false)
            return
        }
        windows.newIncognitoWindow(url: url)
    }
}
