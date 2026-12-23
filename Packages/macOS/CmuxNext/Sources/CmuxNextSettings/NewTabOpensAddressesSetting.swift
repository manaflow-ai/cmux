/// `tabs.newTabOpensAddresses` in cmux.json: on (the default), the web New Tab page opens a typed or
/// pasted URL or path; off, the page sends it to the agent as the prompt and offers no address rows.
public nonisolated enum NewTabOpensAddressesSetting {
}

nonisolated extension NewTabOpensAddressesSetting {
    /// A missing key is the default with no diagnostic; a bad value is the default plus a diagnostic.
    static func parse(_ root: JSONValue) -> (Bool, SettingsDiagnostic?) {
        guard let value = root.value(at: configPath) else { return (fallback, nil) }
        guard let enabled = value.boolValue else {
            return (fallback, SettingsDiagnostic(kind: .invalidValue, path: "tabs.newTabOpensAddresses", message: "expected true or false"))
        }
        return (enabled, nil)
    }
}
