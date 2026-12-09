import Foundation
import WebKit

/// WebKit HTTPS-First ("Always use secure connections", CMUX-2526) and Safe
/// Browsing navigation gating (CMUX-2524).
extension WebKitEngine {
    /// Applies `browser.httpsFirst` to future WebKit configurations and records
    /// the mode used when upgrading public `http://` navigations.
    public func setHTTPSFirst(_ mode: BrowserHTTPSFirstMode) {
        httpsFirstMode = mode
    }

    /// Connects the App's `SafeBrowsingService` to WebKit navigations and downloads.
    public func configureSafeBrowsing(_ service: SafeBrowsingService) {
        safeBrowsing = service
        syncSafeBrowsing()
    }

    /// Applies the current `browser.safeBrowsing` toggle to every open WebKit tab.
    public func syncSafeBrowsing() {
        for tab in openTabs.allObjects where !tab.isClosed {
            // Keep WebKit's synchronous SafariSafeBrowsingLibrary off AppKit; the app's
            // SafeBrowsingService performs the custom check asynchronously.
            tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        }
    }

    /// Checks for a ClickFix shell command placed on the clipboard right after
    /// the person clicks or presses a key inside a public WebKit tab (CMUX-2524).
    func scheduleClickFixCheck(on tab: WebKitTab) {
        let enabled = safeBrowsing?.isEnabled ?? true
        guard enabled, let url = tab.state.url,
              let reach = BrowserHostReach(url: url), reach.isPublic else { return }
        clickFixObserver.scheduleCheck(sourceURL: url, enabled: { [weak self] in
            self?.safeBrowsing?.isEnabled ?? true
        }) { [weak self, weak tab] finding in
            guard let self, let tab, !tab.isClosed else { return }
            let origin = PageInfoSite.origin(of: url) ?? reach.host
            tab.enqueuePrompt(.clickFixWarning(preview: finding.preview), origin: origin) { [weak self] response in
                if response == .accept { self?.clickFixObserver.clearClipboard() }
            }
        }
    }

    /// Hosts the person chose "Continue to HTTP site" for in `profile` this run.
    func proceededHTTPHosts(for profile: BrowserProfileID) -> Set<String> {
        insecureHTTPExceptions[profile] ?? []
    }

    /// Remembers "Continue to HTTP site" for `host` in `profile` until quit.
    func allowInsecureHTTPHost(_ host: String, profile: BrowserProfileID) {
        let normalized = BrowserHostReach(host).host
        insecureHTTPExceptions[profile, default: []].insert(normalized)
    }

    /// Decides policy for a WebKit navigation action (main frame, subframe, or
    /// `target="_blank"` new window): runs Safe Browsing on subframes and main
    /// frames, upgrades eligible main-frame GET/HEAD `http://` navigations under
    /// HTTPS-First, and breaks HTTPS→HTTP downgrade redirect loops with the
    /// HTTPS-First interstitial.
    func admitNavigation(_ navigationAction: WKNavigationAction, url: URL, in tab: WebKitTab,
                         preferences: WKWebpagePreferences,
                         decide: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let targetFrame = navigationAction.targetFrame else {
            // `target="_blank"` / new window: never hijack the opener tab; still gate on Safe Browsing.
            admitSubresourceOrPopup(url, isMainFrame: true, in: tab) { decide($0 ? .allow : .cancel, preferences) }
            return
        }
        guard targetFrame.isMainFrame else {
            // Subframes: run Safe Browsing (including FRAME_ONLY threats) without altering main-frame state.
            admitSubresourceOrPopup(url, isMainFrame: false, in: tab) { decide($0 ? .allow : .cancel, preferences) }
            return
        }
        let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
        let isIdempotent = method == "GET" || method == "HEAD"
        if let pending = pendingHTTPSUpgrades[tab.id] {
            if Self.sameEndpoint(url, pending.upgraded) {
                // Our own upgraded https:// navigation proceeding: keep `pending` intact.
            } else if Self.sameEndpoint(url, pending.originalHTTP) {
                // Server redirected our upgraded https:// load back to http://:
                // stop the redirect loop and show the HTTPS-First interstitial.
                pendingHTTPSUpgrades.removeValue(forKey: tab.id)
                decide(.cancel, preferences)
                showHTTPSFirstInterstitial(url, in: tab)
                return
            } else {
                // Any other navigation supersedes the previous pending upgrade so
                // a later explicit HTTPS error is never misclassified as an upgrade failure.
                pendingHTTPSUpgrades.removeValue(forKey: tab.id)
            }
        }
        if isIdempotent, navigationAction.navigationType != .backForward,
           let upgraded = upgradeHTTPNavigationIfNeeded(url, in: tab) {
            decide(.cancel, preferences)
            tab.load(upgraded)
            return
        }
        tab.navigationSourceSite = PageInfoSite.origin(of: tab.state.url ?? url)
        admitMainFrameLoad(url, in: tab) { decide($0 ? .allow : .cancel, preferences) }
    }

    private func admitSubresourceOrPopup(_ url: URL, isMainFrame: Bool, in tab: WebKitTab,
                                         decide: @escaping @MainActor (Bool) -> Void) {
        guard let service = safeBrowsing, service.covers(url, profile: tab.profileID) else { return decide(true) }
        if let immediate = service.immediateVerdict(url, isMainFrame: isMainFrame, profile: tab.profileID) {
            if case .unsafe = immediate { return decide(false) }
            return decide(true)
        }
        let profile = tab.profileID
        Task {
            if case .unsafe = await service.verdict(url, isMainFrame: isMainFrame, profile: profile) {
                decide(false)
            } else {
                decide(true)
            }
        }
    }

    /// Returns an upgraded `https://` URL when HTTPS-First should upgrade `url`
    /// in `tab`, recording the original `http://` URL so a TLS/connection failure
    /// shows the HTTPS-First interstitial instead of a generic error.
    func upgradeHTTPNavigationIfNeeded(_ url: URL, in tab: WebKitTab) -> URL? {
        guard let upgraded = httpsFirstMode.upgradedURL(for: url, proceededHosts: proceededHTTPHosts(for: tab.profileID)) else {
            return nil
        }
        pendingHTTPSUpgrades[tab.id] = (upgraded: upgraded, originalHTTP: url)
        return upgraded
    }

    /// Clears any pending HTTPS-First upgrade for `tab` once a document commits or closes.
    func clearPendingHTTPSUpgrade(for tab: WebKitTab) {
        pendingHTTPSUpgrades.removeValue(forKey: tab.id)
    }

    /// Rewrites a provisional load failure into an HTTPS-First interstitial ONLY
    /// when it matches the exact upgraded `https://` URL we initiated, and always
    /// clears `pendingHTTPSUpgrades[tab.id]` so stale entries never downgrade later
    /// explicit HTTPS certificate errors.
    func resolveProvisionalFailure(_ error: BrowserLoadError, for tab: WebKitTab) -> BrowserLoadError {
        guard let pending = pendingHTTPSUpgrades.removeValue(forKey: tab.id) else { return error }
        guard let failing = error.failingURL,
              failing.scheme?.lowercased() == "https",
              Self.sameEndpoint(failing, pending.upgraded),
              HTTPSUpgradeFallback.fallsBack(error) else {
            return error
        }
        return BrowserLoadError.httpsFirstWarning(for: pending.originalHTTP)
    }

    /// Synthesizes a native HTTPS-First interstitial for `originalHTTP` in `tab`.
    func showHTTPSFirstInterstitial(_ originalHTTP: URL, in tab: WebKitTab) {
        let id = tab.allocateNavigationID()
        tab.apply(.started(id, url: originalHTTP))
        tab.apply(.failed(id, BrowserLoadError.httpsFirstWarning(for: originalHTTP)))
    }

    /// Handles Proceed on a Safe Browsing or HTTPS-First warning page for `tab`;
    /// returns true if handled (so `WebKitTab+Challenges` keeps only certificate bypass).
    func proceedPastSecurityWarning(in tab: WebKitTab) -> Bool {
        guard let error = tab.state.loadError, let url = error.failingURL else { return false }
        if error.safeBrowsingThreat != nil {
            safeBrowsing?.proceed(to: url, profile: tab.profileID)
            tab.load(url)
            return true
        }
        if error.isHTTPSFirstWarning, let host = url.host() {
            allowInsecureHTTPHost(host, profile: tab.profileID)
            tab.load(url)
            return true
        }
        return false
    }

    /// Synthesizes a native Safe Browsing interstitial for `url` in `tab`.
    func showSafeBrowsingInterstitial(_ url: URL, threat: SafeBrowsingThreat, in tab: WebKitTab) {
        let id = tab.allocateNavigationID()
        tab.apply(.started(id, url: url))
        tab.apply(.failed(id, BrowserLoadError.safeBrowsing(threat: threat, failingURL: url)))
    }

    private static func sameEndpoint(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host(percentEncoded: false)?.lowercased() == rhs.host(percentEncoded: false)?.lowercased()
            && lhs.port == rhs.port
            && lhs.path == rhs.path
    }
}
