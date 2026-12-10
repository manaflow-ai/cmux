import Foundation

extension SettingsController {
    /// Writes `browser.learnedWebKitSites` with `host` added (its protected media failed in a
    /// Chromium tab, which moved to WebKit) through `setSetting`; does nothing when it is there or
    /// names no host. Returns whether it was added.
    @discardableResult
    public func addLearnedWebKitSite(host: String) async throws -> Bool {
        guard let host = BrowserSiteEngines.learnedPattern(host) else { return false }
        let current = snapshot.browserSiteEngines.learned
        guard !current.contains(host) else { return false }
        try await setSetting(at: BrowserSiteEngines.learnedPath, to: .array((current + [host]).map(JSONValue.string)), by: .currentRun())
        return true
    }
}
