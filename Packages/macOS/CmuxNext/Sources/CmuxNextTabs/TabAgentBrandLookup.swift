import CmuxAgentBrands

/// Pure agent brand metadata lookups exposed by `CmuxNextTabs` so `CmuxNextBridge` does not import `CmuxAgentBrands`.
public nonisolated struct TabAgentBrandLookup {
    public nonisolated init() {}

    /// Canonical brand raw id for an agent, harness, alias, or provider id.
    public static func brandID(for agent: String?) -> String? {
        AgentBrandCatalog.brand(for: agent)?.rawValue
    }

    /// Canonical brand raw id when the catalog also carries a drawn mark spec for it.
    public static func markBrandID(for agent: String?) -> String? {
        guard let brand = AgentBrandCatalog.brand(for: agent), AgentBrandCatalog.spec(for: brand) != nil else { return nil }
        return brand.rawValue
    }

    /// Display name ("Claude Code", "Codex") for a listed agent id, or nil when unknown.
    public static func displayName(for id: String) -> String? {
        let lower = id.lowercased()
        return AgentBrandCatalog.agents.first { $0.id == lower }?.name
    }
}
