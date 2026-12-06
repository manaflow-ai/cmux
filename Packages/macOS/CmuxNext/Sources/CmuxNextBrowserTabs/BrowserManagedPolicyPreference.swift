public import CmuxNextBrowser
public import CmuxNextSettings

/// The organization's Chrome enterprise policies reach both engines
/// (plans/cmux-next/chrome-enterprise-policy-DESIGN.md): Chromium reads
/// Chrome's policy domain itself from its start, and WebKit tabs follow the
/// managed `URLBlocklist` / `URLAllowlist` (Chrome's domain under cmux's
/// browser domain, read by the settings controller) on every load.
@MainActor
public struct BrowserManagedPolicyPreference {
    public init() {}
    static func follow(_ settings: SettingsController, webKit: WebKitEngine, cef: CEFEngine, loops: BrowserPreferenceLoops) {
        cef.chromePolicyID = {
            ChromePolicyDocument.nativePolicyDomain(cmuxBrowser: CFChromePolicyReader(domain: ChromePolicyDocument.cmuxDomain).read())
        }
        loops.add(ObservationLoop { [weak settings, weak webKit] in
            guard let settings, let webKit else { return }
            let filter = BrowserURLFilter(managedPolicy: settings.managedPolicy)
            if webKit.urlFilter != filter { webKit.urlFilter = filter }
        })
    }
}
