import CmuxAgentBrands
import Testing

/// Austin, 2026-12-15: the Mac keeps the Claude spark and the OpenAI logo for Claude Code and Codex; their own
/// app marks are an opt-in (`appearance.officialAgentIcons`, `AgentBrandCatalog.officialMarks`). The iPhone app
/// draws the official ones. These pass `official:` instead of flipping the process-wide switch, which other
/// suites read in parallel.
struct OfficialAgentMarksTests {
    @Test func theDefaultMarksAreTheSparkAndTheOpenAILogo() {
        for (input, brand) in AgentBrandCatalog.resolutionCases {
            #expect(AgentBrandCatalog.brand(for: input, official: false) == brand, "\(input)")
        }
        #expect(AgentBrandCatalog.brand(for: "claude", official: false) == AgentBrandID.claude)
        #expect(AgentBrandCatalog.brand(for: "codex", official: false) == AgentBrandID.openai)
    }

    @Test func officialMarksSwitchOnlyTheAgentsOwnIds() {
        for (input, brand) in AgentBrandCatalog.officialResolutionCases {
            #expect(AgentBrandCatalog.brand(for: input, official: true) == brand, "\(input)")
        }
        // A Claude model's spark and the OpenAI provider keep their marks.
        #expect(AgentBrandCatalog.brand(for: "claude-model", official: true) == AgentBrandID.claude)
        #expect(AgentBrandCatalog.brand(for: "openai", official: true) == AgentBrandID.openai)
        #expect(AgentBrandCatalog.spec(for: .claudecode) != nil)
        #expect(AgentBrandCatalog.spec(for: .codex) != nil)
    }

    @Test func theCatalogListsEachAgentsOfficialMark() {
        let claude = AgentBrandCatalog.agents.first { $0.id == "claude" }
        let codex = AgentBrandCatalog.agents.first { $0.id == "codex" }
        #expect(claude?.brand == AgentBrandID.claude && claude?.officialBrand == AgentBrandID.claudecode)
        #expect(codex?.brand == AgentBrandID.openai && codex?.officialBrand == AgentBrandID.codex)
    }
}
