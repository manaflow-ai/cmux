/// `tabs.agentTabGroups` in cmux.json: the tabs an agent opens in a pane join one tab group per agent, named for
/// the agent, so each agent's pages stand together under its own chip (Lawrence 2026-12-04, CMUX-2251). On by
/// default. Settings, the palette's setting toggle, `cmux settings set` and agents (layout only) write it.
public nonisolated enum AgentTabGroupsSetting {
}

nonisolated extension AgentTabGroupsSetting {
    /// A missing key is the default with no diagnostic; a bad value is the default plus a diagnostic.
    static func parse(_ root: JSONValue) -> (Bool, SettingsDiagnostic?) {
        guard let value = root.value(at: configPath) else { return (fallback, nil) }
        guard let enabled = value.boolValue else {
            return (fallback, SettingsDiagnostic(kind: .invalidValue, path: "tabs.agentTabGroups", message: "expected true or false"))
        }
        return (enabled, nil)
    }
}
