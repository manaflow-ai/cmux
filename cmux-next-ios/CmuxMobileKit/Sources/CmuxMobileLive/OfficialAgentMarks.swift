import CmuxAgentBrands

/// The iPhone app draws Claude Code's and Codex's own app marks (Claude Code's pixel mascot, the Codex mark)
/// wherever an agent's mark is drawn. The shared catalog (Packages/Shared/CmuxAgentBrands) defaults to the
/// Claude spark and the OpenAI logo, which the Mac keeps unless a person turns on Settings > Appearance >
/// Official Agent Icons (Austin 2026-12-15, a Mac-only call; Aziz keeps the official marks on iPhone).
/// Parity: cmux-next-ios/verify/parity-mac/2026-12-15-official-agent-icons.md.
public enum OfficialAgentMarks {
    /// Turns the official marks on for this process; the app calls it at launch, before any view draws a mark.
    public static func enable() {
        AgentBrandCatalog.officialMarks = true
    }
}
