/// `browser.safeBrowsing` and `browser.httpsFirst` in cmux.json (CMUX-2524, CMUX-2526).
/// Constants (`safeBrowsingPath`, `safeBrowsingDefault`, `httpsFirstPath`, `httpsFirstDefault`)
/// come from `schemas/settings/source/browser.json` (`SettingsSchema+Browser.generated.swift`).
public nonisolated struct BrowserSecuritySetting: Hashable, Sendable {
    public var safeBrowsing: Bool
    public var httpsFirst: BrowserHTTPSFirstSetting

    public static let fallback = BrowserSecuritySetting(
        safeBrowsing: safeBrowsingDefault,
        httpsFirst: httpsFirstDefault
    )

    public init(safeBrowsing: Bool = safeBrowsingDefault, httpsFirst: BrowserHTTPSFirstSetting = httpsFirstDefault) {
        self.safeBrowsing = safeBrowsing
        self.httpsFirst = httpsFirst
    }

    static func apply(_ root: JSONValue, to snapshot: inout CmuxConfigSnapshot) {
        let (value, diags) = parse(root)
        snapshot.browserSecurity = value
        snapshot.diagnostics += diags
    }

    static func parse(_ root: JSONValue) -> (BrowserSecuritySetting, [SettingsDiagnostic]) {
        var result = fallback
        var diagnostics: [SettingsDiagnostic] = []

        if let value = root.value(at: safeBrowsingPath) {
            if let enabled = value.boolValue {
                result.safeBrowsing = enabled
            } else {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "browser.safeBrowsing", message: "expected true or false"))
            }
        }
        if let value = root.value(at: httpsFirstPath) {
            if let raw = value.stringValue, let parsed = BrowserHTTPSFirstSetting(rawValue: raw) {
                result.httpsFirst = parsed
            } else {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: "browser.httpsFirst", message: "expected balanced, strict, or off"))
            }
        }
        return (result, diagnostics)
    }
}
