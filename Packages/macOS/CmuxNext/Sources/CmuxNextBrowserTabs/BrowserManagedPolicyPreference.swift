public import CmuxNextBrowser
import CmuxNextCompat
public import CmuxNextSettings
import Observation

/// The organization's browser policies reach both engines
/// (plans/cmux-next/chrome-enterprise-policy-DESIGN.md): Chromium reads
/// Chrome's policy domain itself from its start, and WebKit tabs follow the
/// managed `URLBlocklist` / `URLAllowlist` (Chrome's domain under cmux's
/// browser domain, read by the settings controller) on every load. The locks
/// kept from classic cmux (`BrowserOriginPolicy`, `DisableTLSTrustBypass`)
/// hold in both engines.
@MainActor
public struct BrowserManagedPolicyPreference {
    public init() {}
    public static func follow(_ settings: SettingsController, webKit: WebKitEngine, cef: CEFEngine) {
        cef.chromePolicyID = {
            ChromePolicyDocument.nativePolicyDomain(cmuxBrowser: CFChromePolicyReader(domain: ChromePolicyDocument.cmuxDomain).read())
        }
        // Before the first restored page loads: the settings' own first read comes after it.
        let forced = settings.forcedManagedValuesNow()
        apply(forced, browserOff: forced["browser.enabled"] == .bool(false), webKit: webKit, cef: cef)
        // task-owner: app-lifetime observation of the managed policy; settings and engines weak.
        Task { [weak settings, weak webKit, weak cef] in
            guard let settings else { return }
            for await read in ObservationStream({ ManagedRead(settings) }) {
                guard let webKit, let cef else { return }
                // Not loaded yet: the values read above hold.
                guard let read else { continue }
                apply(read.policy, browserOff: read.browserOff, webKit: webKit, cef: cef)
            }
        }
    }

    /// The policy as the settings controller loaded it, nil before its first load.
    private struct ManagedRead: Equatable, Sendable {
        let policy: [String: JSONValue]
        /// An administrator turned `browser.enabled` off; the person's own choice only stops new tabs.
        let browserOff: Bool

        @MainActor init?(_ settings: SettingsController) {
            guard settings.loadCount > 0 else { return nil }
            policy = settings.managedPolicy
            browserOff = settings.managedKeys["browser.enabled"] != nil && !settings.snapshot.linkRouting.browserEnabled
        }
    }

    static func apply(_ policy: [String: JSONValue], browserOff: Bool, webKit: WebKitEngine, cef: CEFEngine) {
        let blockAllDownloads = ChromeBrowserPolicy.downloadRestrictions(policy) == .all
        webKit.siteSettings.managedBlockAllDownloads = blockAllDownloads
        cef.stores.siteSettings.managedBlockAllDownloads = blockAllDownloads
        let filter = BrowserURLFilter(managedPolicy: policy)
        if webKit.urlFilter != filter { webKit.urlFilter = filter }
        // One set for both engines (`BrowserSharedStores`).
        let locks = cef.stores.managedLocks
        let origins = BrowserOriginPolicy(managedPolicy: policy, browserOff: browserOff)
        let refusesBypass = policy["DisableTLSTrustBypass"] == .bool(true)
        guard locks.origins != origins || locks.refusesCertificateBypass != refusesBypass else { return }
        (locks.origins, locks.refusesCertificateBypass) = (origins, refusesBypass)
        webKit.managedLocksChanged()
        cef.managedLocksChanged()
    }
}
