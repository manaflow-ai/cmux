import Foundation

/// Safe Browsing and HTTPS-First wiring on `CEFRuntime` and `CEFEngine`
/// (CMUX-2524, CMUX-2526). Owned by the composition root (`AppServices`),
/// injected here without static singletons.
extension CEFRuntime {
    /// Installs `service` as Chromium's Safe Browsing gate and syncs the
    /// shim's hold state when Chromium is already running.
    func installSafeBrowsing(_ service: SafeBrowsingService) {
        if let existing = safeBrowsingGate, existing.service === service {
            existing.sync()
            return
        }
        let gate = CEFSafeBrowsingGate(
            service: service,
            answer: { [weak self] token, refuse in
                _ = self?.shim?.downloadSecurity.safeBrowsingAnswer(token, refuse ? 1 : 0)
            },
            setHolding: { [weak self] on in
                self?.shim?.downloadSecurity.safeBrowsingSetEnabled(on ? 1 : 0)
            }
        )
        safeBrowsingGate = gate
        if state == .ready { gate.sync() }
    }

    /// Updates Chromium's HTTPS-First mode (`0` off, `1` balanced, `2` strict)
    /// across all live profiles and future profiles.
    func setHTTPSFirst(_ mode: BrowserHTTPSFirstMode) {
        httpsFirstMode = mode
        if state == .ready { shim?.downloadSecurity.setHTTPSFirst(mode.shimMode) }
    }

    /// Re-applies Safe Browsing and HTTPS-First preferences as soon as CEF
    /// finishes `CefInitialize`.
    func applySecuritySettings() {
        shim?.downloadSecurity.setHTTPSFirst(httpsFirstMode.shimMode)
        safeBrowsingGate?.sync()
    }

    /// Checks for a ClickFix shell command placed on the clipboard right after
    /// the person interacts with a public web page (CMUX-2524).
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

extension CEFEngine {
    /// Connects the App's `SafeBrowsingService` to Chromium's request gate
    /// and download verifier. Call at composition root and whenever
    /// `browser.safeBrowsing` changes.
    public func configureSafeBrowsing(_ service: SafeBrowsingService) {
        CEFRuntime.shared.installSafeBrowsing(service)
    }

    /// Syncs Chromium's Safe Browsing hold with `service.isActive` after a
    /// live Settings toggle change.
    public func syncSafeBrowsing() {
        CEFRuntime.shared.safeBrowsingGate?.sync()
    }

    /// Applies `browser.httpsFirst` to Chromium profiles now and when CEF starts.
    public func setHTTPSFirst(_ mode: BrowserHTTPSFirstMode) {
        CEFRuntime.shared.setHTTPSFirst(mode)
    }
}
