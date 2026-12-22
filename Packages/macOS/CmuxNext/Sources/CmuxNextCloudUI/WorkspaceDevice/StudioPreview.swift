import AppKit
import WebKit

/// One website data store per workspace tab and port. The preview has no
/// script handler, no access to the composer and no shared cookie jar.
final class StudioPreview: NSObject, WKNavigationDelegate {
    let work: String
    let tab: String
    let view: WKWebView
    var request = ""
    var lastUsed = Date()
    var onEvent: (([String: Any]) -> Void)?
    private var address: URLComponents?
    private var port: Int?
    private var loaded = false
    private var closed = false
    private var parked = true
    private var seed: Task<Void, Never>?

    init(work: String, tab: String, frame: NSRect) {
        self.work = work
        self.tab = tab
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        if #available(macOS 14.0, *) {
            config.preferences.inactiveSchedulingPolicy = .suspend
        }
        view = WKWebView(frame: frame, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.isHidden = true

    }

    func sameServer(as url: String) -> Bool {
        guard let address else { return true }
        guard let next = URLComponents(string: url) else { return false }
        return (address.port ?? 80) == (next.port ?? 80)
    }

    func begin(id: String, url: String) {
        seed?.cancel()
        view.stopLoading()
        request = id
        address = URLComponents(string: url)
    }

    // WebKit can suspend JS and layout when a view is outside the hierarchy.
    // Hiding it alone leaves timers, video and background work running.
    func show(in root: NSView, visible: Bool) {
        if parked == visible {
            parked = !visible
            view.setAllMediaPlaybackSuspended(!visible, completionHandler: nil)
        }
        if visible {
            if view.superview == nil { root.addSubview(view) }
            view.isHidden = !loaded
        } else {
            view.isHidden = true
            view.removeFromSuperview()
        }
    }

    func load(_ e: [String: Any]) {
        guard !closed, e["work"] as? String == work, e["tab"] as? String == tab,
              e["request"] as? String == request, let raw = e["text"] as? String,
              let url = URL(string: raw), url.scheme == "http", url.host == "127.0.0.1",
              url.user == nil, url.password == nil, let p = url.port, (1...65535).contains(p)
        else { return }
        port = p
        // The helper only supplies this capability to the native preview.
        // Seed it with HTTPOnly enabled, before making the first request.
        if let name = e["state"] as? String, let value = e["id"] as? String {
            let prefix = "fexe_preview_"
            let hex: (String) -> Bool = { $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
            guard name.hasPrefix(prefix), name.utf8.count == prefix.utf8.count + 32,
                  hex(String(name.dropFirst(prefix.count))), value.utf8.count == 64, hex(value),
                  let cookie = HTTPCookie.cookies(withResponseHeaderFields: [
                    "Set-Cookie": "\(name)=\(value); Path=/; HttpOnly; SameSite=Strict"
                  ], for: url).first, cookie.isHTTPOnly else { fail("Couldn’t authorize this preview."); return }
            let cookies = view.configuration.websiteDataStore.httpCookieStore
            let current = request
            seed?.cancel()
            seed = Task { [weak self] in
                await cookies.setCookie(cookie)
                guard let self, !Task.isCancelled, !self.closed, self.request == current else { return }
                self.visit(url)
            }
        } else if url.path.hasPrefix("/.fexe/") {
            // Older helpers bootstrap the same cookie with a private redirect.
            visit(url)
        }
    }

    private func visit(_ url: URL) {
        loaded = true
        view.isHidden = parked
        view.load(URLRequest(url: url))
    }

    private func accepts(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port == port &&
            port != nil && url.user == nil && url.password == nil
    }

    private func reportLocation() {
        guard !closed, let url = view.url, accepts(url), !url.path.hasPrefix("/.fexe/"),
              var routed = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let address else { return }
        routed.host = address.host
        routed.port = address.port
        guard let publicURL = routed.string, publicURL.utf8.count < 8192 else { return }
        onEvent?(["type":"previewLocation", "tab":tab, "work":work, "request":request,
                  "text":publicURL, "back":view.canGoBack, "forward":view.canGoForward])
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !closed, webView === view, let url = action.request.url, action.targetFrame != nil,
              accepts(url) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        reportLocation()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        reportLocation()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        handle(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        handle(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("The preview process exited. Reload to reconnect.")
    }

    private func handle(_ error: any Error) {
        let e = error as NSError
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == WKError.errorDomain && e.code == 102 { return }
        fail("Couldn’t load this workspace preview.")
    }

    private func fail(_ reason: String) {
        guard !closed else { return }
        loaded = false
        view.isHidden = true
        onEvent?(["type":"previewError", "tab":tab, "work":work, "request":request, "text":reason])
    }

    func close() {
        closed = true
        onEvent = nil
        seed?.cancel()
        seed = nil
        view.navigationDelegate = nil
        view.stopLoading()
        view.removeFromSuperview()
    }
}
