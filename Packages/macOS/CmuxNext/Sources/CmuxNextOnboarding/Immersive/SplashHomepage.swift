import AppKit
import CmuxNextBrowser
import WebKit

/// Frame the homepage like a browser in a two-column cmux workspace.
/// Scaling the viewport keeps WebKit's minimum font size from changing the layout.
@MainActor
final class SplashHomepage {
    private static let pageWidth = 630
    // The browser needs room for the header, introduction and both links.
    static let terminalShare = 0.42
    private weak var placeholder: NSImageView?
    private var requestedLoad = false

    static func viewport(for size: CGSize) -> BrowserEmulation? {
        guard size.width > 0, size.height > 0 else { return nil }
        let height = floor(CGFloat(pageWidth) * size.height / size.width)
        return BrowserEmulation(width: pageWidth, height: Int(height), deviceScaleFactor: 1,
                                userAgent: "", chromiumCallsJSON: "[]")
    }

    /// Poll alongside the other two splash panes. Never restart an in-flight request.
    func prepare(_ tab: any BrowserTab) async -> Bool {
        guard let viewport = Self.viewport(for: tab.contentView.frame.size) else { return false }
        if let engine = tab as? any BrowserEmulating, engine.deviceEmulation != viewport {
            engine.applyEmulation(viewport)
        }
        if tab.state.url == nil, !tab.state.isLoading, !requestedLoad {
            requestedLoad = true
            tab.load(ImmersiveDemoContent.splashWebappBrowserURL)
        }
        let state = tab.state
        if state.hasEndedLoad, !state.isLoading, state.loadError == nil, state.url?.host() == "cmux.com" {
            // Match the scroll position of the bundled preview, just below the sticky navigation.
            _ = try? await tab.evaluate("window.scrollTo({ top: 64, behavior: 'instant' })", world: .page, gesture: .agent)
            placeholder?.removeFromSuperview()
            return true
        }

        // Keep the same framing while the page loads or the Mac is
        // offline. This view belongs to the disposable showcase tab only.
        if placeholder == nil, let browser = tab as? WebKitTab,
           let url = Bundle.module.url(forResource: "TourHomepage", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            let view = NSImageView(frame: browser.webView.bounds)
            let width = CGFloat(Self.pageWidth)
            image.size = NSSize(width: width, height: image.size.height * width / image.size.width)
            view.image = image
            view.imageAlignment = .alignTop
            view.imageScaling = .scaleNone
            view.autoresizingMask = [.width, .height]
            browser.webView.addSubview(view)
            placeholder = view
        }
        return state.loadError != nil
    }
}
