public import Foundation
import WebKit

/// Navigation commands that name the navigation they start, and the raw
/// navigation events, for callers that wait on one navigation (the browser
/// automation driver's load waits). The state machine keeps only the active
/// navigation; these keep every id, so a waiter can tell its own commit from
/// another document's (a fresh web view's about:blank, a superseded load).
/// The person's commands (BrowserTab) start here too: on a hung page each ends its process first and runs in the new
/// one (`WebKitTab+HungExit`).
extension WebKitTab {
    public func load(_ url: URL) {
        if endsHungPageFirst({ [weak self] in self?.load(url) }) { return }
        automaticDownloads.userGesture()
        startLoad(url)
    }
    public func goBack() {
        if endsHungPageFirst({ [weak self] in self?.goBack() }) { return }
        if webView.canGoBack || !restored.step(by: -1) { startGoBack() }
    }
    public func goForward() {
        if endsHungPageFirst({ [weak self] in self?.goForward() }) { return }
        if webView.canGoBack || !restored.step(by: 1) { startGoForward() }
    }
    public func reload() {
        if endsHungPageFirst({ [weak self] in self?.reload() }) { return }
        startReload()
    }

    public func stop() {
        if resumeIfSuspended() { webView.stopLoading() }
        // Whatever committed keeps the page area from now on, so WebKit draws
        // its background again even if no `didFail` follows the stop.
        pageDidFinish()
        apply(.stopped)
    }

    /// Loads `url`; returns the id the navigation's events carry, nil when
    /// WebKit started none (closed tab, or a load WebKit refused).
    @discardableResult
    public func startLoad(_ url: URL) -> BrowserNavigationID? {
        guard !isClosed, resumeIfSuspended() else { return nil }
        let navigation = if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
        return register(navigation)
    }

    @discardableResult
    public func startGoBack() -> BrowserNavigationID? {
        guard resumeIfSuspended() else { return nil }
        return register(webView.goBack())
    }

    @discardableResult
    public func startGoForward() -> BrowserNavigationID? {
        guard resumeIfSuspended() else { return nil }
        return register(webView.goForward())
    }

    @discardableResult
    public func startReload() -> BrowserNavigationID? {
        if webView.url == nil, let url = state.url { return startLoad(url) }
        guard resumeIfSuspended() else { return nil }
        if let navigation = webView.reload() { return register(navigation) }
        // A page whose process ended with no history entry (it ended mid-load, or was a string load): WebKit's reload
        // starts only a blank process, no navigation, and the sad tab stayed. It loads its address instead.
        return state.processExit == nil ? nil : state.url.flatMap { startLoad($0) }
    }

    /// Hard Reload (``BrowserCacheBypassingReload``): the page from the server, past every cache.
    public func reloadBypassingCache() {
        if endsHungPageFirst({ [weak self] in self?.reloadBypassingCache() }) { return }
        if webView.url == nil, let url = state.url {
            startLoad(url)
            return
        }
        guard resumeIfSuspended() else { return }
        _ = register(webView.reloadFromOrigin())
    }

    /// Calls `handler` with every navigation event as the tab applies it,
    /// including those of superseded navigations, which the state machine
    /// ignores. Stop with `removeNavigationObserver`.
    public func observeNavigationEvents(_ handler: @escaping (BrowserNavigationEvent) -> Void) -> UUID {
        let id = UUID()
        navigationObservers[id] = handler
        return id
    }

    public func removeNavigationObserver(_ id: UUID) {
        navigationObservers[id] = nil
    }

    /// The id for a navigation WebKit returned; its delegate callbacks,
    /// which come later, find the same id.
    private func register(_ navigation: WKNavigation?) -> BrowserNavigationID? {
        navigation.flatMap { navigationID(for: $0, creating: true) }
    }
}
