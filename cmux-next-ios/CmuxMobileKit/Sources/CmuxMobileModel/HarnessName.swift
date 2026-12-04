import Foundation

/// A harness id as people read it, the same on every phone surface (workspace rows, the chat's
/// header and model menu, the feed). acpmux profiles of a family keep its name: `codex-*` is
/// Codex, `claude-*` is Claude. The stress rig's mock Codex (`codex-mock`, `cmux dev stress-mock`)
/// says it is a mock.
public enum HarnessName {
    /// The family acpmux forks by: `claude`, `claude-*` and `cmux` are Claude's; `codex`, `codex-*` Codex's.
    public static func family(of harness: String) -> String {
        let id = harness.lowercased()
        if id == "claude" || id.hasPrefix("claude-") || id == "cmux" { return "claude" }
        if id == "codex" || id.hasPrefix("codex-") { return "codex" }
        return id
    }

    /// "Claude", "Codex", "Codex (mock)", "Claude (CodeRouter)", "OpenCode", else the id capitalized;
    /// nil for an empty id.
    public static func display(_ harness: String) -> String? {
        let id = harness.lowercased()
        switch id {
        case "": return nil
        case "claude": return "Claude"
        case "claude-cr": return "Claude (CodeRouter)"
        case "codex": return "Codex"
        case "codex-mock": return "Codex (mock)"
        case "opencode": return "OpenCode"
        default:
            if id.hasPrefix("codex-") { return "Codex" }
            return harness.prefix(1).uppercased() + harness.dropFirst()
        }
    }
}
