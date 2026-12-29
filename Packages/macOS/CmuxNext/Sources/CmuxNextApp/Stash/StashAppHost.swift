import CmuxNextCompat; import CmuxNextDaemon; import CmuxNextDaemonService
import CmuxNextStash

/// The App's side of Stash (CmuxNextStash): this Mac's daemon, the windows and the pages.
@MainActor
final class StashAppHost: StashHost {
    private weak var services: AppServices?
    let localDaemon: any StashDaemonEndpoint

    init(_ services: AppServices) {
        self.services = services
        localDaemon = services.daemon
    }

    var stashImportEngine: String {
        if case .open(let choice)? = services?.cache.browserTabs.resolve(requested: nil) { return choice.engine.rawValue }
        return BrowserEngineTag.webkit.rawValue
    }

    var stashRestorePane: String? {
        guard let services, let focused = services.windows.active?.focusedPane?.pane,
              services.machines.daemon(forPane: focused).isLocal else { return nil }
        return focused.resourceID?.rawValue
    }

    func showRestored(_ reopened: StashReopenedItem, asWorkspace: Bool) {
        guard let services else { return }
        DaemonClosedHistory.show(StateResourceClient.ReopenedItem(reopened), kind: asWorkspace ? .workspace : .tab, daemon: services.daemon, services: services)
    }
}
