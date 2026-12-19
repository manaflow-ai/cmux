public import Foundation

/// Canned Page Info data for `MockBrowserTab` (demos and tests).
public struct MockPageInfoData {
    public var settings = BrowserSharedStores.inMemory().siteSettings
    public var darkPages: DarkPagesStore?
    public var supported: Set<SitePermissionKind> = Set(SitePermissionKind.allCases)
    public var certificates: [Data] = []
    /// Cookie domains the page's jar holds (".cdn.example.com").
    public var cookieDomains: [String] = []
    public var otherDataDomains: [String] = []
    public var thirdPartyPolicy: ThirdPartyCookiePolicy = .allowed
    public var live: [SitePermissionKind: SitePermissionSetting] = [:]
    public var inUse: Set<SitePermissionKind> = []
    /// Every change Page Info pushed to the engine, in order.
    public private(set) var appliedChanges: [(SitePermissionKind, SitePermissionSetting, String)] = []
    public private(set) var deletedDomains: [String] = []
    /// What the next "Delete site data" throws (an engine whose cookie jar is unreadable); nil deletes.
    public var deleteFailure: PageInfoSiteDataDeleteError?
    /// The page was loaded past a certificate warning the user turned off.
    public var certificateWarningsOff = false
    /// Pages the warning page's Proceed loaded, in order.
    public var certificateProceeds: [URL] = []

    public init() {}

    mutating func recordChange(_ kind: SitePermissionKind, _ setting: SitePermissionSetting, _ origin: String) {
        appliedChanges.append((kind, setting, origin))
    }

    mutating func delete(_ domains: [String]) {
        let targets = Set(domains.map(SiteDomain.registrable))
        deletedDomains += domains
        cookieDomains.removeAll { targets.contains(SiteDomain.registrable($0)) }
        otherDataDomains.removeAll { targets.contains(SiteDomain.registrable($0)) }
    }
}

extension MockBrowserTab: PageInfoProviding {
    public var pageInfoSettings: SiteSettingsRegistry { pageInfoFake.settings }
    public var darkPagesStore: DarkPagesStore? { pageInfoFake.darkPages }
    public var supportedSitePermissions: Set<SitePermissionKind> { pageInfoFake.supported }
    public var pageInfoInUse: Set<SitePermissionKind> { pageInfoFake.inUse }

    public func pageInfoCertificateChain() async -> [Data] { pageInfoFake.certificates }

    public func pageInfoSiteData(pageHost: String?) async -> SiteDataSummary {
        .grouping(cookieDomains: pageInfoFake.cookieDomains, otherDataDomains: pageInfoFake.otherDataDomains,
                  pageHost: pageHost, thirdPartyPolicy: pageInfoFake.thirdPartyPolicy)
    }

    public func pageInfoDeleteSiteData(domains: [String]) async throws(PageInfoSiteDataDeleteError) {
        if let failure = pageInfoFake.deleteFailure { throw failure }
        pageInfoFake.delete(domains)
    }

    public func pageInfoLivePermissions(origin: String) async -> [SitePermissionKind: SitePermissionSetting] { pageInfoFake.live }

    public func pageInfoDidChange(_ kind: SitePermissionKind, to setting: SitePermissionSetting, origin: String) async {
        pageInfoFake.recordChange(kind, setting, origin)
    }
}

extension MockBrowserTab: BrowserCertificateWarningRevoking {
    public var certificateWarningsTurnedOff: Bool { pageInfoFake.certificateWarningsOff }
    public var certificateWarningScope: BrowserCertificateWarningScope { engineKind == .cef ? .profile : .site }
    public var canTurnOnCertificateWarnings: Bool { engineKind == .cef || pageInfoFake.certificateWarningsOff }

    public func turnOnCertificateWarnings() async -> Bool {
        guard canTurnOnCertificateWarnings else { return false }
        pageInfoFake.certificateWarningsOff = false
        reload()
        return true
    }
}

extension MockBrowserTab: BrowserCertificateBypassing {
    public func proceedPastCertificateError() {
        guard let url = state.loadError?.failingURL else { return }
        pageInfoFake.certificateProceeds.append(url)
        pageInfoFake.certificateWarningsOff = true
        load(url)
    }
}
