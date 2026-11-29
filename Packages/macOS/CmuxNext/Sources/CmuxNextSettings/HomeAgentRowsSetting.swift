// The path and default are generated from schemas/settings/source/home.json
// (Schema/SettingsSchema+Home.generated.swift).

/// `home.agentRowsInChief` in cmux.json: a Chief's conversation shows a row for each subagent it started or
/// messaged (its pill, with how long it has worked). On by default; off hides those rows, and the agent pane still
/// lists every message (cmux#66633: a person who does not want them in the Chief chat).
public nonisolated struct HomeAgentRowsSetting {
    public nonisolated init() {}
    public static let key = configPath.joined(separator: ".")
}
