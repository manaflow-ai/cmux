public import Foundation

extension BrowserURLFilter {
    /// A preview hosted inside this tab must honor the same managed URL rules.
    @MainActor public static func blocks(_ url: URL, in tab: WebKitTab) -> Bool {
        guard let engine = tab.engine else { return true }
        return engine.urlFilter.blocks(url) || engine.stores.managedLocks.origins.blocks(url)
    }
}

extension WebKitEngine {
    /// Shows cmux's error page for a page the organization's URL blocklist
    /// refused, as Chromium shows ERR_BLOCKED_BY_ADMINISTRATOR.
    func showBlockedByOrganization(_ url: URL, in tab: WebKitTab) {
        let id = tab.allocateNavigationID()
        tab.apply(.started(id, url: url))
        let error = ChromiumNetError(code: ChromiumNetError.blockedByAdministrator, text: "net::ERR_BLOCKED_BY_ADMINISTRATOR")
        tab.apply(.failed(id, error.loadError(failingURL: url, engineShowsPage: false)))
    }
}
