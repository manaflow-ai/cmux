import AppKit
import CmuxNextBrowser
import WebKit

/// The showcase tab supplies the browser chrome. Only this nonpersistent view
/// visits the site, so replaying the tour cannot use profile cookies or add history.
@MainActor
final class SplashHomepage: NSView, WKNavigationDelegate {
    private static let pageWidth = 630
    static let terminalShare = 0.42
    static let tabURL = URL(string: "data:text/html;charset=utf-8;cmux-demo=cmux.com,%3Ctitle%3Ecmux%3C/title%3E")!

    let page: WKWebView
    private let fallback = NSImageView()

    static func viewport(for size: CGSize) -> BrowserEmulation? {
        guard size.width > 0, size.height > 0 else { return nil }
        let height = floor(CGFloat(pageWidth) * size.height / size.width)
        return BrowserEmulation(width: pageWidth, height: Int(height), deviceScaleFactor: 1,
                                userAgent: "", chromiumCallsJSON: "[]")
    }

    /// The local preview is ready immediately. Its live page can finish after
    /// the splash animation, or fail and leave the same image in place.
    static func install(in tab: any BrowserTab, load: (WKWebView) -> Void = { _ = $0.load(URLRequest(url: ImmersiveDemoContent.splashWebappBrowserURL)) }) -> Bool {
        guard let browser = tab as? WebKitTab, let viewport = viewport(for: tab.contentView.frame.size) else { return false }
        browser.applyEmulation(viewport)
        let host = browser.webView
        guard !host.subviews.contains(where: { $0 is SplashHomepage }) else { return true }
        let preview = SplashHomepage(frame: host.bounds)
        host.addSubview(preview)
        load(preview.page)
        return true
    }

    override init(frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        page = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        page.navigationDelegate = self
        page.appearance = NSAppearance(named: .darkAqua)
        page.isHidden = true
        if let url = Bundle.module.url(forResource: "TourHomepage", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            let width = CGFloat(Self.pageWidth)
            image.size = NSSize(width: width, height: image.size.height * width / image.size.width)
            fallback.image = image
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

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse {
            guard http.url?.scheme == "https", http.url?.host() == "cmux.com", (200..<300).contains(http.statusCode) else { return .cancel }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host() == "cmux.com" else { return }
        webView.evaluateJavaScript("window.scrollTo({ top: 64, behavior: 'instant' })") { [weak self] _, error in
            guard let self, error == nil else { return }
            page.isHidden = false
        }
    }
}
