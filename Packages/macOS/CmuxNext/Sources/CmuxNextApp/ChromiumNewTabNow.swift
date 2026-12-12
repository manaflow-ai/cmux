import CmuxNextBrowser
import CmuxNextBrowserHistory
import CmuxNextDaemon
import CmuxNextRemoteLocalhostService
import Foundation

/// A Chromium tab on the New Tab page, or on any address opened here, made synchronously when Chromium already runs
/// so the toolbar paints on frame 0 (`PL-cef-tab`). Anything async (restored history, proxy, cold Chromium) uses `TabContentCache.browser(for:)`.
struct ChromiumNewTabNow {
    let cache: TabContentCache

    func page(_ tab: TabModel, url: URL?, pane: BrowserPaneID? = nil, startsInBackground: Bool = false) -> (any BrowserTab)? {
        guard let url, BrowserNewTabPage.isNewTabPage(url) || cache.browserTabs.wasOpenedHere(tab), cache.chromiumNow.runs() else { return nil }
        let key = tab.id, requests = cache.pageRequests
        var configuration = BrowserTabConfiguration(id: BrowserTabID(rawValue: key), profile: cache.browserProfile?(key) ?? .default, initialURL: url, pane: pane, startsInBackground: startsInBackground)
        guard requests.proxiedTabs.plan(for: key, url: url, base: configuration) == .notProxied else { return nil }
        if let remote = requests.services?.remoteLocalhost {
            guard case .profile(let navigationGuard) = remote.storePlan(for: tab, url: url) else { return nil }
            configuration.navigationGuard = navigationGuard
        }
        // Claim closed history only after all bail-outs; stand-ins are never reopens (#37384).
        if !ProvisionalTab.isProvisional(surface: tab.surface) {
            configuration = requests.closedHistories.restoring(configuration, url: url, local: cache.browserTabs.daemon(for: tab).isLocal, tab: key)
        }
        return cache.chromiumNow.make(configuration)
    }

    static func paneID(of pane: PaneController) -> BrowserPaneID { BrowserPaneID(rawValue: "pane-\(pane.state.map { String(describing: $0.id) } ?? "-")-\(pane.paneKey)") }
    static func paneID(for tab: TabModel, on daemon: DaemonService, services: AppServices?) -> BrowserPaneID? { daemon.store.pane(holding: tab).flatMap { services?.paneController(for: $0) }.map(paneID(of:)) }
}

/// How `ChromiumNewTabNow` makes a page in the current turn (`TabContentCache.chromiumNow`; tests replace it per cache).
@MainActor struct ChromiumNow {
    var runs: () -> Bool
    var make: (BrowserTabConfiguration) -> (any BrowserTab)?
    var pendingBackgroundLoads: Set<String> = []

    init(_ cef: CEFEngine) { (runs, make) = ({ cef.isRunning }, { cef.makeTabIfRunning($0) }) }
}
