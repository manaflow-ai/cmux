import Foundation

/// Owns Chromium's Safe Browsing gate, HTTPS-First mode, and ClickFix
/// clipboard observer for `CEFRuntime` (CMUX-2524, CMUX-2526, CMUX-2530).
/// Kept as a standalone controller so `CEFRuntime` and `CEFEngine` do not grow.
@MainActor
public final class CEFSecurityController {
    var safeBrowsingGate: CEFSafeBrowsingGate?
    var httpsFirstMode: BrowserHTTPSFirstMode = .balanced
    let clickFixObserver = ClickFixClipboardObserver()

    init() {}

    /// Connects the App's `SafeBrowsingService` to Chromium's request gate.
    public func configureSafeBrowsing(_ service: SafeBrowsingService) {
        installSafeBrowsing(service, runtime: .shared)
    }

    /// Syncs Chromium's Safe Browsing hold with `service.isActive`.
    public func syncSafeBrowsing() {
        safeBrowsingGate?.sync()
    }

    /// Applies `browser.httpsFirst` to Chromium profiles now and when CEF starts.
    public func setHTTPSFirst(_ mode: BrowserHTTPSFirstMode) {
        httpsFirstMode = mode
        let runtime = CEFRuntime.shared
        if runtime.state == .ready { runtime.shim?.downloadSecurity.setHTTPSFirst(mode.shimMode) }
    }

    /// Configures Safe Browsing against `runtime`.
    func installSafeBrowsing(_ service: SafeBrowsingService, runtime: CEFRuntime) {
        if let existing = safeBrowsingGate, existing.service === service {
            existing.sync()
            return
        }
        let gate = CEFSafeBrowsingGate(
            service: service,
            answer: { [weak runtime] token, refuse in
                _ = runtime?.shim?.downloadSecurity.safeBrowsingAnswer(token, refuse ? 1 : 0)
            },
            setHolding: { [weak runtime] on in
                runtime?.shim?.downloadSecurity.safeBrowsingSetEnabled(on ? 1 : 0)
            }
        )
        safeBrowsingGate = gate
        if runtime.state == .ready { gate.sync() }
    }

    /// Applies the initial HTTPS-First mode before `CefInitialize` so the first
    /// context initialized during startup already reads the configured value.
    func applyBeforeInitialize(to shim: CEFShimLibrary) {
        shim.downloadSecurity.setHTTPSFirst(httpsFirstMode.shimMode)
    }

    /// Re-applies Safe Browsing and HTTPS-First preferences right after `CefInitialize`.
    func apply(to shim: CEFShimLibrary) {
        shim.downloadSecurity.setHTTPSFirst(httpsFirstMode.shimMode)
        safeBrowsingGate?.sync()
    }

    /// Dispatches one `CMUX_SHIM_SAFE_BROWSING_CHECK` event.
    func check(browserID: Int32, token: Int32, mainFrame: Bool, url: String, profile: BrowserProfileID?, shim: CEFShimLibrary?) {
        if let gate = safeBrowsingGate {
            gate.check(browserID: browserID, token: token, mainFrame: mainFrame, url: url, profile: profile)
        } else {
            _ = shim?.downloadSecurity.safeBrowsingAnswer(token, 0)
        }
    }

    /// Returns the Safe Browsing threat for a refused main-frame ERR_ABORTED load.
    func refusedThreat(code: Int, url: String, browserID: Int32?) -> SafeBrowsingThreat? {
        code == -3 ? safeBrowsingGate?.service.refusedThreat(for: url, browserID: browserID) : nil
    }

    /// Handles Proceed on a Safe Browsing warning page for `tab`; returns true if handled.
    func proceedIfSafeBrowsing(on tab: CEFTab) -> Bool {
        guard let error = tab.state.loadError, error.safeBrowsingThreat != nil, let url = error.failingURL else { return false }
        safeBrowsingGate?.service.proceed(to: url, profile: tab.profileID)
        tab.load(url)
        return true
    }

    /// Drops per-browser refusal records when a tab closes.
    func forgetBrowser(_ browserID: Int32) {
        safeBrowsingGate?.service.forgetRefusals(for: browserID)
    }

    /// Schedules a bounded ClickFix clipboard check right after user input on a public web tab.
    func scheduleClickFixCheck(on tab: CEFTab) {
        let enabled = safeBrowsingGate?.service.isEnabled ?? true
        guard enabled, let url = tab.committedURL ?? tab.state.url,
              let reach = BrowserHostReach(url: url), reach.isPublic else { return }
        clickFixObserver.scheduleCheck(sourceURL: url, enabled: { [weak self] in
            self?.safeBrowsingGate?.service.isEnabled ?? true
        }) { [weak self, weak tab] finding in
            guard let self, let tab, !tab.isClosed else { return }
            let origin = PageInfoSite.origin(of: url) ?? reach.host
            tab.enqueuePrompt(.clickFixWarning(preview: finding.preview), origin: origin) { [weak self] response in
                if response == .accept { self?.clickFixObserver.clearClipboard() }
            }
        }
    }
}

/// Process-wide access to Chromium's security controller without adding methods to `CEFEngine`.
@MainActor
public struct CEFSecurity {
    public init() {}
    public static func configureSafeBrowsing(_ service: SafeBrowsingService) {
        CEFRuntime.shared.security.configureSafeBrowsing(service)
    }

    public static func syncSafeBrowsing() {
        CEFRuntime.shared.security.syncSafeBrowsing()
    }

    public static func setHTTPSFirst(_ mode: BrowserHTTPSFirstMode) {
        CEFRuntime.shared.security.setHTTPSFirst(mode)
    }
}
