/// `appearance.officialAgentIcons` in cmux-next.json: Claude Code and Codex draw their own app marks (Claude
/// Code's pixel mascot, the Codex mark) instead of the Claude spark and the OpenAI logo. Off by default
/// (Austin 2026-12-15: the Mac keeps the old marks; the official ones are an opt-in in Settings > Appearance
/// and the Command Palette's settings toggles). ``SettingsApplier`` pushes it to
/// `DesignSettings.officialAgentIcons`, which sets `AgentBrandCatalog.officialMarks` and the pages'
/// `data-agent-icons`. A model's maker (a Claude model's spark, OpenAI) keeps its mark either way.
///
/// Read from the snapshot's document, not stored: only a literal `true` turns it on.
public nonisolated struct OfficialAgentIconsSetting: Sendable {
    // `configPath` and `fallback` (off) are generated from schemas/settings/source/appearance.json.

    /// Makes the value from its parts.
    public init() {}

    /// The value in `root`: on only for a literal `true`.
    public func value(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.boolValue ?? Self.fallback
    }
}
