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
        let enabled = safeBrowsing?.isEnabled ?? true
        for tab in openTabs.allObjects where !tab.isClosed {
            tab.webView.configuration.preferences.isFraudulentWebsiteWarningEnabled = enabled
        }
    }

    /// Checks for a ClickFix shell command placed on the clipboard right after
    /// the person clicks inside a public WebKit tab (CMUX-2524).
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

    /// Clears any pending HTTPS-First upgrade for `tab` once a document commits.
    func clearPendingHTTPSUpgrade(for tab: WebKitTab) {
        pendingHTTPSUpgrades.removeValue(forKey: tab.id)
    }

    /// If a provisional load failure matches a pending HTTPS-First upgrade for
    /// `tab`, consumes it and returns the original `http://` URL so the tab can
    /// show the native HTTPS-First interstitial.
    func consumeFailedHTTPSUpgrade(for tab: WebKitTab, error: BrowserLoadError) -> URL? {
        guard let pending = pendingHTTPSUpgrades[tab.id],
              let failing = error.failingURL,
              failing.host()?.lowercased() == pending.upgraded.host()?.lowercased(),
              HTTPSUpgradeFallback.fallsBack(error) else {
            return nil
        }
        pendingHTTPSUpgrades.removeValue(forKey: tab.id)
        return pending.originalHTTP
    }

    /// Synthesizes a native Safe Browsing interstitial for `url` in `tab`.
    func showSafeBrowsingInterstitial(_ url: URL, threat: SafeBrowsingThreat, in tab: WebKitTab) {
        let id = tab.allocateNavigationID()
        tab.apply(.started(id, url: url))
        tab.apply(.failed(id, BrowserLoadError.safeBrowsing(threat: threat, failingURL: url)))
    }
}
