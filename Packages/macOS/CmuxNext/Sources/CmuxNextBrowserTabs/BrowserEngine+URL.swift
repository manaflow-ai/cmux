public import CmuxNextBrowser
public import CmuxNextDaemon
public import Foundation

extension CmuxNextDaemon.BrowserEngine {
    /// The engine a URL needs: Chromium for its internal pages
    /// (ChromiumInternalURL) and `view-source:` (only Chromium shows a
    /// page's source, as BrowserURLResolver.isChromiumOnlyTyped says), else
    /// nil (the default engine decides).
    public nonisolated static func engine(for url: URL?) -> String? {
        guard let url, ChromiumInternalURL.needsChromium(url) || url.scheme?.lowercased() == "view-source" else { return nil }
        return CmuxNextDaemon.BrowserEngine.cef.rawValue
    }
}
