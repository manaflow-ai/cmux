import Foundation

/// Orders Chromium `loadURL` and `reload` shim calls behind any in-flight `CEFDevToolsCallOrder`
/// work (for example, a large `Page.addScriptToEvaluateOnNewDocument` encoding off the main actor)
/// while running synchronously when the browser's queue is idle.
@MainActor
enum CEFTabNavigationOrder {
    static func load(_ tab: CEFTab, browser: Int32, url: String, navigation id: BrowserNavigationID) {
        tab.runtime.devToolsOrder.post(browser) { [weak tab] in
            guard let tab, !tab.isClosed, tab.browserID == browser, tab.navigation == id else { return false }
            tab.runtime.shim?.loadURL(browser, url)
            return true
        }
    }

    static func loadAdopted(_ tab: CEFTab, browser: Int32, url: String) {
        tab.runtime.devToolsOrder.post(browser) { [weak tab] in
            guard let tab, tab.runtime.tabsByBrowser[browser] === tab, tab.browserID == browser, !tab.isClosed else { return false }
            tab.runtime.shim?.loadURL(browser, url)
            return true
        }
    }

    static func reload(_ tab: CEFTab, browser: Int32, bypassingCache: Bool) {
        tab.runtime.devToolsOrder.post(browser) { [weak tab] in
            guard let tab, !tab.isClosed, tab.browserID == browser else { return false }
            if bypassingCache { tab.runtime.shim?.reloadIgnoreCache(browser) } else { tab.runtime.shim?.reload(browser) }
            return true
        }
    }
}
