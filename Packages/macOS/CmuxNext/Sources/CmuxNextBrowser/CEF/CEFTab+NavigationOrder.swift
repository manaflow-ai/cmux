import Foundation

extension CEFTab {
    /// Sends `loadURL` in `browserID`'s DevTools call order (`CEFDevToolsCallOrder`): synchronously
    /// when idle, else right after queued large DevTools calls finish encoding so loads never
    /// overtake `Page.addScriptToEvaluateOnNewDocument`.
    func loadOrdered(_ browserID: Int32, url: String, navigation id: BrowserNavigationID) {
        runtime.devToolsOrder.post(browserID) { [weak self] in
            guard let self, !self.isClosed, self.browserID == browserID, self.navigation == id else { return false }
            self.runtime.shim?.loadURL(browserID, url)
            return true
        }
    }

    /// Sends `reload` in `browserID`'s DevTools call order (`CEFDevToolsCallOrder`).
    func reloadOrdered(_ browserID: Int32, bypassingCache: Bool) {
        runtime.devToolsOrder.post(browserID) { [weak self] in
            guard let self, !self.isClosed, self.browserID == browserID else { return false }
            if bypassingCache { self.runtime.shim?.reloadIgnoreCache(browserID) } else { self.runtime.shim?.reload(browserID) }
            return true
        }
    }
}
