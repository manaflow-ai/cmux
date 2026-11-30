/// `browser.siteInfo.agentRows` in cmux.json (RFD 0125 D9): on, the site-info popover opens with
/// "Agents on this site" (each live browser grant's agent, tier, time left and Revoke, and the
/// site's agent default) and the profile menu lists the profile's grants. Off by default while the
/// site-info redraw is on UI hold. `configPath` and `fallback` come from
/// schemas/settings/source/browser.json (SettingsSchema+Browser.generated.swift).
public nonisolated struct SiteInfoAgentRowsSetting: Sendable {
    /// Creates the `browser.siteInfo.agentRows` parser.
    public init() {}

    /// The value in the effective settings `root` (``CmuxConfigSnapshot/root``), read live like
    /// `diagnostics.hangReports`: on only when the key is `true`.
    public func value(in root: JSONValue) -> Bool { parse(root).0 }

    /// Absent is off; a value that is not a bool is off plus a diagnostic.
    func parse(_ root: JSONValue) -> (Bool, SettingsDiagnostic?) {
        guard let value = root.value(at: Self.configPath) else { return (Self.fallback, nil) }
        guard let on = value.boolValue else {
            return (Self.fallback, SettingsDiagnostic(kind: .invalidValue, path: "browser.siteInfo.agentRows", message: "expected true or false"))
        }
        return (on, nil)
    }
}
