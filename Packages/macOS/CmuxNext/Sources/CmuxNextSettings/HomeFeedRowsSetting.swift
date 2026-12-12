// The path and default are generated from schemas/settings/source/home.json
// (Schema/SettingsSchema+Home.generated.swift).

/// `home.feedInChief` in cmux.json: the main Chief's conversation shows the Feed's notices (updates,
/// pull requests) as read-only lines among its messages (`HomeFeedRow`). They are the person's only:
/// the Chief never reads them. Off by default; enable it to opt in.
public nonisolated struct HomeFeedRowsSetting {
    public nonisolated init() {}
    public static let key = configPath.joined(separator: ".")
}
