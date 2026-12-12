import CmuxNextBrowser
import CmuxNextRemoteLocalhost
import Foundation

/// A web link opened from a remote machine's pane: a dev server's bind host (`0.0.0.0`, `[::]`) reads as
/// `localhost`, and a loopback page opens in a Chromium tab so it reaches that machine's localhost through
/// its forward, never this Mac's.
@MainActor
enum RemoteLoopbackClick {
    /// The link to open and the engine it must open in (nil: the person's default).
    static func route(_ url: URL, from pane: PaneController?, adopting page: (any BrowserTab)?, services: AppServices?) -> (URL, String?) {
        guard let pane, !pane.daemon.isLocal else { return (url, nil) }
        let url = LoopbackHost.normalizedRemoteClickURL(url)
        let forcesChromium = page == nil && LoopbackHost(url: url)?.isLoopback == true && services?.cache.browserTabs.cefUnavailable() == nil
        return (url, forcesChromium ? BrowserEngineTag.cef.rawValue : nil)
    }
}
