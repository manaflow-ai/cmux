import Testing
@testable import CmuxMobileModel

/// A tab running Claude Code or Codex draws its agent's logo; any other agent draws buddy, and other
/// tabs keep their symbols (Aziz, 2026-12-15).
@Suite struct WorkspaceTabAgentMarkTests {
    @Test func claudeAndCodexTabsDrawTheirLogos() {
        #expect(WorkspaceTab(id: "a", kind: .agent, title: "Say hi", harness: "claude").systemImage == "cmux.agent.claude")
        #expect(WorkspaceTab(id: "b", kind: .agent, title: "Ho", harness: "codex").systemImage == "cmux.agent.codex")
        // A profile id draws its family's mark.
        #expect(WorkspaceTab(id: "c", kind: .agent, title: "x", harness: "claude-sr2").systemImage == "cmux.agent.claude")
        // A terminal running an agent CLI shows the agent.
        #expect(WorkspaceTab(id: "d", kind: .terminal, title: "zsh", harness: "Codex").systemImage == "cmux.agent.codex")
    }

    @Test func otherTabsKeepTheirSymbols() {
        #expect(WorkspaceTab(id: "a", kind: .agent, title: "Bot", harness: "lint-bot").systemImage == "cmux.buddy")
        #expect(WorkspaceTab(id: "b", kind: .agent, title: "Chat").systemImage == "cmux.buddy")
        #expect(WorkspaceTab(id: "c", kind: .terminal, title: "zsh").systemImage == "apple.terminal")
        #expect(WorkspaceTab(id: "d", kind: .browser, title: "Docs", harness: "claude").systemImage == "globe")
    }
}
