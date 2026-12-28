import CmuxNextBrowserCore
public import CmuxNextCompat
public import Foundation

extension DaemonBrowserEngine {
    /// The engine a URL needs: Chromium for its internal pages
    /// (ChromiumInternalURL), else nil (the default engine decides).
    public nonisolated static func engine(for url: URL?) -> String? {
        guard let url, ChromiumInternalURL.needsChromium(url) else { return nil }
        return DaemonBrowserEngine.cef.rawValue
    }
}
