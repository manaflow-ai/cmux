import AppKit
import CmuxNextBrowser
import ImageIO
import WebKit

/// The showcase tab supplies the browser chrome. Only this nonpersistent view
/// visits the site, so replaying the tour cannot use profile cookies or add history.
@MainActor
final class SplashHomepage: NSView, WKNavigationDelegate {
    private static let pageWidth = 630
    static let terminalShare = 0.42
    static let tabURL = URL(string: "data:text/html;charset=utf-8;cmux-demo=cmux.com,%3Ctitle%3Ecmux%3C/title%3E")

    let page: WKWebView
    private weak var tab: WebKitTab?

    @concurrent static func loadFallback() async -> CGImage? {
        guard let url = Bundle.module.url(forResource: "TourHomepage", withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func viewport(for size: CGSize) -> BrowserEmulation? {
        guard size.width > 0, size.height > 0 else { return nil }
        let height = floor(CGFloat(pageWidth) * size.height / size.width)
        return BrowserEmulation(width: pageWidth, height: Int(height), deviceScaleFactor: 1,
                                userAgent: "", chromiumCallsJSON: "[]")
    }

    /// The local preview is ready immediately. Its live page can finish after
    /// the splash animation, or fail and leave the same image in place.
    static func install(in tab: any BrowserTab, image: CGImage?,
                        load: (WKWebView, URL) -> Void = { _ = $0.load(URLRequest(url: $1)) }) -> Bool {
        guard let browser = tab as? WebKitTab, let viewport = viewport(for: tab.contentView.frame.size) else { return false }
        browser.applyEmulation(viewport)
        let host = browser.webView
        guard !host.subviews.contains(where: { $0 is SplashHomepage }) else { return true }
        let preview = SplashHomepage(frame: host.bounds, tab: browser, image: image)
        host.addSubview(preview)
        if let url = ImmersiveDemoContent.splashWebappBrowserURL, preview.allows(url) { load(preview.page, url) }
        return true
    }

    private init(frame: NSRect, tab: WebKitTab, image: CGImage?) {
        self.tab = tab
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        page = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        page.navigationDelegate = self
        page.appearance = NSAppearance(named: .darkAqua)
        page.isHidden = true
        let fallback = NSImageView()
        if let image {
            let width = CGFloat(Self.pageWidth)
            let size = NSSize(width: width, height: CGFloat(image.height) * width / CGFloat(image.width))
            fallback.image = NSImage(cgImage: image, size: size)
        }
        fallback.imageAlignment = .alignTop
        fallback.imageScaling = .scaleNone
        for view in [fallback, page] as [NSView] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func allows(_ url: URL?) -> Bool {
        guard let tab, let url, url.scheme == "https", url.host() == "cmux.com", url.port == nil || url.port == 443 else { return false }
        return !BrowserURLFilter.blocks(url, in: tab)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, allows(action.request.url) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse {
            guard allows(http.url), (200..<300).contains(http.statusCode) else { return .cancel }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        guard allows(webView.url) else { return }
        webView.evaluateJavaScript("window.scrollTo({ top: 64, behavior: 'instant' })") { [weak self] _, error in
            guard let self, error == nil else { return }
            page.isHidden = false
        }
    }
}
