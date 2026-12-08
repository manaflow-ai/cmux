@testable import CmuxNextApp
import CmuxNextSettings
import Testing

/// The Chief Settings harness picker offers only harnesses a Chief's own turns can run on: never
/// the Chief harness (the person's chat with a Chief) nor a terminal-only harness, which the brain
/// refuses (`harness_gate`).
@Suite struct ChiefEngineHarnessListTests {
    @Test func theChiefHarnessAndTerminalHarnessesAreNotOffered() {
        let harnesses: [String: JSONValue] = [
            "chief": ["family": "chief"],
            "claude": ["family": "claude", "kind": "claude-stdio"],
            "claude-sr2": ["family": "claude-sr2", "kind": "claude-stdio"],
            "codex": ["family": "codex"],
            "shell": ["family": "shell", "kind": "terminal"],
            "opencode": ["family": "opencode"],
        ]
        #expect(AgentHarnessCenter.chiefEngines(in: harnesses) == ["claude", "claude-sr2", "codex", "opencode"])
    }

    /// acpmux keeps `codex-acp` and `codex-app-server` as aliases of the `codex` bridge: one engine,
    /// offered once, under its official id. Profiles that only share argv (another env or model) stay apart.
    @Test func aliasesOfOneLaunchAreOfferedOnce() {
        let bridge: JSONValue = ["/usr/local/bin/codex", "app-server"]
        let harnesses: [String: JSONValue] = [
            "codex": ["kind": "acp", "argv": bridge, "description": "Codex through codex app-server, in process"],
            "codex-acp": ["kind": "acp", "argv": bridge, "description": "(same as codex)"],
            "codex-app-server": ["kind": "acp", "argv": bridge, "description": "(same as codex)"],
            "claude": ["kind": "claude-stdio", "argv": ["claude"]],
            "claude-work": ["kind": "claude-stdio", "argv": ["claude"], "env": ["CLAUDE_CONFIG_DIR": "/w"]],
            "gemini": ["kind": "acp", "argv": ["gemini", "--experimental-acp"]],
            "antigravity": ["kind": "acp", "argv": ["agy", "acp"]],
            "opencode": ["kind": "acp", "argv": ["opencode", "acp"]],
            "particle": ["kind": "acp", "argv": ["opencode", "acp"], "defaults": ["model": "byo/particle-1"]],
        ]
        #expect(AgentHarnessCenter.chiefEngines(in: harnesses)
            == ["antigravity", "claude", "claude-work", "codex", "gemini", "opencode", "particle"])
    }

    /// A harness acpmux marks unavailable (its launcher is missing) is refused by the brain's gate.
    @Test func unavailableHarnessesAreNotOffered() {
        let harnesses: [String: JSONValue] = [
            "opencode": ["kind": "acp", "argv": ["opencode", "acp"]],
            "particle": ["kind": "acp", "argv": ["particle"], "unavailable": "particle is not on PATH"],
            "pi": ["kind": "acp", "argv": ["pi"], "unavailable": false],
        ]
        #expect(AgentHarnessCenter.chiefEngines(in: harnesses) == ["opencode", "pi"])
    }
}
