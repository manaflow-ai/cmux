public import Foundation

/// Chromium side of Page Info, through CEF's own API over the same stores
/// Chromium's Page Info uses: content settings of the tab's `CefRequestContext`
/// (Chromium's HostContentSettingsMap enforces every kind natively), its
/// `CefCookieManager`, and the visible entry's `CefSSLStatus`. DevTools is
/// used only where CEF has no API: the page's resource tree (which sites
/// the page touched) and `Storage.clearDataForOrigin`.
extension CEFTab: PageInfoProviding {
    /// The App's registry, which the engine handed to the runtime (`CEFRuntime.adopt`).
    public var pageInfoSettings: SiteSettingsRegistry { runtime.stores.siteSettings }

    /// The App's zoom per site, through the runtime as `pageInfoSettings`.
    public var siteZoomLevels: SiteZoomLevels? { runtime.stores.siteZoom }

    public var supportedSitePermissions: Set<SitePermissionKind> { Set(SitePermissionKind.allCases) }

    public var pageInfoInUse: Set<SitePermissionKind> { [] }

    public func pageInfoCertificateChain() async -> [Data] {
        guard let browserID else { return [] }
        if let status = runtime.sslStatus(browserID), !status.chain.isEmpty { return status.chain }
        guard let url = state.url, let origin = PageInfoSite.origin(of: url),
              let json = try? await runtime.devTools(browserID, method: "Network.getCertificate", params: ["origin": origin])
        else { return [] }
        return CEFPageInfoParsing.certificates(json)
    }

    public func pageInfoSiteData(pageHost: String?) async -> SiteDataSummary {
        guard let browserID else { return SiteDataSummary() }
        let hosts = await pageHosts()
        let cookies = ((try? await runtime.cookies(browserID)) ?? []).filter { cookie in hosts.contains { cookie.matches(host: $0) } }
        // Chromium allows third-party cookies unless the user blocks them, and
        // then hides the cookies subpage's third-party section.
        return .grouping(cookieDomains: cookies.map(\.domain), pageHost: pageHost, thirdPartyPolicy: .allowed)
    }

    public func pageInfoDeleteSiteData(domains: [String]) async throws(PageInfoSiteDataDeleteError) {
        guard let browserID else { throw .tabClosed }
        let runtime = runtime
        try await Self.deleteSiteData(
            domains: domains,
            readCookies: { try await runtime.cookies(browserID) },
            deleteCookie: { cookie in _ = try await runtime.deleteCookies(browserID, url: "https://\(cookie.host)/", name: cookie.name) },
            clearStorage: { origin in
                _ = try await runtime.devTools(browserID, method: "Storage.clearDataForOrigin",
                                               params: ["origin": origin, "storageTypes": "all"])
            })
    }

    /// Deletes the cookies of `domains`' sites, then clears their storage
    /// (local, session, IndexedDB, cache, service workers: no CEF API, so
    /// DevTools per origin). Storage is cleared even when the cookies fail;
    /// the first failure (an unreadable jar before all) is thrown after,
    /// never answered as success.
    static func deleteSiteData(
        domains: [String],
        readCookies: () async throws -> [CEFCookie],
        deleteCookie: (CEFCookie) async throws -> Void,
        clearStorage: (String) async throws -> Void
    ) async throws(PageInfoSiteDataDeleteError) {
        let targets = Set(domains.map(SiteDomain.registrable))
        var failure: PageInfoSiteDataDeleteError?
        do {
            let cookies = try await readCookies()
            var deleted: Set<CEFCookie> = []
            var kept = 0
            var reason = ""
            for cookie in cookies where targets.contains(SiteDomain.registrable(cookie.domain)) && deleted.insert(cookie).inserted {
                do {
                    try await deleteCookie(cookie)
                } catch {
                    kept += 1
                    reason = PageInfoSiteDataDeleteError.describe(error)
                }
            }
            if kept > 0 { failure = .cookiesNotDeleted(count: kept, reason: reason) }
        } catch {
            failure = .cookiesUnreadable(reason: PageInfoSiteDataDeleteError.describe(error))
        }
        var uncleared = 0
        var reason = ""
        for domain in targets.sorted() {
            for scheme in ["https", "http"] {
                do {
                    try await clearStorage("\(scheme)://\(domain)")
                } catch {
                    uncleared += 1
                    reason = PageInfoSiteDataDeleteError.describe(error)
                }
            }
        }
        if let failure { throw failure }
        if uncleared > 0 { throw .storageNotCleared(count: uncleared, reason: reason) }
    }

    /// Chromium's site exceptions for `origin`: kinds whose value differs
    /// from the profile default (what Chromium counts as changed), including
    /// answers the user gave to Chromium's own prompts.
    public func pageInfoLivePermissions(origin: String) async -> [SitePermissionKind: SitePermissionSetting] {
        guard let browserID else { return [:] }
        var result: [SitePermissionKind: SitePermissionSetting] = [:]
        // Automatic downloads are cmux's (`AutomaticDownloadGate`), not Chromium's.
        for kind in supportedSitePermissions where kind != .automaticDownloads {
            guard let value = runtime.contentSetting(browserID, url: origin, kind: kind),
                  value != runtime.contentSetting(browserID, url: nil, kind: kind),
                  let setting = value.siteSetting else { continue }
            result[kind] = setting
        }
        return result
    }

    public func pageInfoDidChange(_ kind: SitePermissionKind, to setting: SitePermissionSetting, origin: String) async {
        applyToChromium(kind, setting, origin: origin)
    }

    // MARK: Engine hooks (CEFTab+Events)

    /// A document committed: reset activity and push the shared store's
    /// decisions for its origin into Chromium (decisions made in a WebKit tab
    /// of the same profile included). Chromium persists them, so later loads
    /// of the origin start with them.
    func pageInfoDocumentCommitted(_ url: URL?) {
        let origin = url.flatMap(PageInfoSite.origin(of:))
        pageInfoActivity.documentCommitted(origin: origin)
        syncSecurityFromChromium()
        guard let origin, browserID != nil else { return }
        let store = sitePermissions
        Task { [weak self] in
            await store.whenLoaded()
            guard let self else { return }
            for (kind, setting) in store.decisions[origin] ?? [:] {
                self.applyToChromium(kind, setting, origin: origin)
            }
        }
    }

    /// Refines the scheme-level security with Chromium's SSL status:
    /// certificate errors the user proceeded through and mixed content.
    func syncSecurityFromChromium() {
        guard let browserID, state.url?.scheme == "https", let status = runtime.sslStatus(browserID) else { return }
        let security: BrowserSecurityState = if status.hasCertificateError {
            .broken
        } else if status.hasMixedContent {
            .mixedContent
        } else {
            .secure
        }
        if security != state.security { machine.apply(.securityChanged(security)) }
    }

    /// The default value clears Chromium's exception ("Ask (default)");
    /// others store one. Automatic downloads stay with cmux's gate, which
    /// reads the shared store itself (`leaveAutomaticDownloadsToCmux`). A
    /// location Allow, while the helper serves location, stays in the store:
    /// the shim keeps it out of Chromium (`shim_site.mm`), so it answers each
    /// prompt and the helper's session gets that answer's consent.
    private func applyToChromium(_ kind: SitePermissionKind, _ setting: SitePermissionSetting, origin: String) {
        guard let browserID, kind != .automaticDownloads else { return }
        let value: CEFContentSetting = setting == kind.defaultSetting ? .default : CEFContentSetting(setting)
        runtime.setContentSetting(browserID, url: origin, kind: kind, value: value)
    }

    /// Hosts of the page and of every frame and resource it loaded.
    private func pageHosts() async -> [String] {
        var urls: [String] = state.url.map { [$0.absoluteString] } ?? []
        if let browserID, let tree = try? await runtime.devTools(browserID, method: "Page.getResourceTree") {
            urls += CEFPageInfoParsing.resourceOrigins(tree)
        }
        return Array(Set(urls.compactMap { URL(string: $0)?.host() }))
    }
}
