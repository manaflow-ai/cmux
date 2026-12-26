import Foundation

/// C entry for a main-frame navigation about to start, a redirect included (main thread, CEF's UI
/// thread). Returns 1 when the organization blocks the page.
let cefPageBlockedCallback: CEFShimLibrary.PageBlockedFn = { context, browser, url in
    // Off the main thread nothing can be read: refused, since a lock may hold.
    guard let context, let url, Thread.isMainThread else { return 1 }
    let address = UInt(bitPattern: context), text = String(cString: url)
    return MainActor.assumeIsolated { // main-proof: guarded by Thread.isMainThread in the guard above
        CEFRuntime.from(address)?.blocksPage(text, browser: browser) == false ? 0 : 1
    }
}

extension CEFRuntime {
    /// Whether the organization blocks the page at `address`. Its tab then shows why, on the next
    /// main turn: this runs inside Chromium's navigation, which must end first.
    func blocksPage(_ address: String, browser: Int32) -> Bool {
        let origins = stores.managedLocks.origins
        guard origins != .none else { return false }
        // An address Foundation cannot read cannot be matched with a rule either.
        let url = URL(string: address)
        guard url.map(origins.blocks) ?? true else { return false }
        DispatchQueue.main.async { [weak self] in // main-proof: a DispatchQueue.main block runs on the main thread
            MainActor.assumeIsolated { self?.tabsByBrowser[browser]?.showBlockedByOrganization(url) }
        }
        return true
    }

    /// The pages already open answer to locks that just changed (``WebKitEngine/managedLocksChanged()``).
    func managedLocksChanged() {
        let locks = stores.managedLocks
        shim?.setCertificateBypassRefused(locks.refusesCertificateBypass ? 1 : 0)
        if !locks.refusesCertificateBypass { profilesWithoutCertificateBypass = [] }
        for tab in tabsByBrowser.values {
            if let url = tab.state.url, locks.origins.blocks(url) { tab.reload() }
            forgetCertificateBypasses(of: tab)
        }
    }

    /// Chromium remembers in the profile which warnings a person proceeded past, across launches:
    /// while nobody may, the profile's choices are forgotten once, and a page loaded by one loads again.
    func forgetCertificateBypasses(of tab: CEFTab) {
        guard stores.managedLocks.refusesCertificateBypass, let browser = tab.browserID,
              profilesWithoutCertificateBypass.insert(tab.profileID).inserted else { return }
        let profile = tab.profileID
        // task-owner: one call into Chromium, answered or failed by the runtime.
        Task { [weak self] in
            guard let self else { return }
            guard await clearCertificateExceptions(browser) else {
                profilesWithoutCertificateBypass.remove(profile)
                return
            }
            for tab in tabsByBrowser.values where tab.profileID == profile && tab.certificateWarningsTurnedOff { tab.reload() }
        }
    }
}

extension CEFEngine {
    /// The pages already open answer to locks that just changed. Chromium that has not started
    /// takes them at its start.
    public func managedLocksChanged() {
        adoptStores()
        CEFRuntime.shared.managedLocksChanged()
    }
}

extension CEFTab {
    /// cmux's error page for a page the organization refused, as Chromium shows
    /// ERR_BLOCKED_BY_ADMINISTRATOR.
    func showBlockedByOrganization(_ url: URL?) {
        let id = makeNavigationID()
        // Chromium still reports the refused load as aborted: not this one's end.
        navigation = nil
        machine.apply(.started(id, url: url))
        let error = ChromiumNetError(code: ChromiumNetError.blockedByAdministrator, text: "net::ERR_BLOCKED_BY_ADMINISTRATOR")
        machine.apply(.failed(id, error.loadError(failingURL: url, engineShowsPage: false)))
    }
}
