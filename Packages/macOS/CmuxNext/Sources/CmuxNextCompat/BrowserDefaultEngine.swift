public import Foundation

/// `browser.defaultEngine` in cmux.json: the engine a browser tab uses when
/// it is created without an explicit engine (New Browser Tab, the "+" menu,
/// links from terminals, `cmux browser open`). Chromium unless set.
public nonisolated enum BrowserDefaultEngine: String, Sendable, Hashable, CaseIterable {
    case chromium
    case webkit
}

/// Site-specific engine rules (`browser.siteEngines` and learned WebKit sites)
/// queried by `CmuxNextBrowserTabs` without depending on `CmuxNextSettings`.
public protocol BrowserSiteEngineMatching: Sendable {
    func engine(for url: URL?) -> BrowserDefaultEngine?
    func applyingLearnedSites() -> Self
}
