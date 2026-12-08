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

    /// acpmux keeps `codex-acp` and `codex-app-server` as aliases of the `codex` bridge, and
    /// `github-copilot` is opencode with a default model: one engine each, offered once, under the
    /// official (else shortest) id. A profile with its own env (`particle`, `claude-work`) stays.
    @Test func aliasesOfOneLaunchAreOfferedOnce() {
        let bridge: JSONValue = ["/usr/local/bin/codex", "app-server"]
        let opencode: JSONValue = ["/opt/homebrew/bin/opencode", "acp"]
        let harnesses: [String: JSONValue] = [
            "codex": ["argv": bridge, "description": "Codex through codex app-server, in process"],
            "codex-acp": ["argv": bridge, "description": "(same as codex)"],
            "codex-app-server": ["argv": bridge, "description": "(same as codex)"],
            "claude": ["kind": "claude-stdio", "argv": ["claude"]],
            "claude-work": ["kind": "claude-stdio", "argv": ["claude"], "env": ["CLAUDE_CONFIG_DIR": "/w"]],
            "antigravity": ["argv": ["agy", "acp"]],
            "opencode": ["argv": opencode],
            "github-copilot": ["argv": opencode, "model": "github-copilot/gpt-5-mini"],
            "particle": ["argv": opencode, "env": ["ACPMUX_OWN_ENDPOINT": "https://x"], "model": "byo/particle-1"],
        ]
        #expect(AgentHarnessCenter.chiefEngines(in: harnesses)
            == ["antigravity", "claude", "claude-work", "codex", "opencode", "particle"])
    }

    /// Not offered: a harness acpmux marks unavailable, the Cloud v2 chat bridge, and another
    /// harness whose probe failed (not signed in). An official engine whose probe failed stays, so
    /// the card can say how to sign in.
    @Test func harnessesThatCannotRunAChiefTurnAreNotOffered() {
        let harnesses: [String: JSONValue] = [
            "opencode": ["argv": ["opencode", "acp"]],
            "particle": ["argv": ["particle"], "unavailable": "particle is not on PATH"],
            "pi": ["argv": ["pi"], "unavailable": false],
            "cloud-v2": ["family": "cloud-v2", "argv": ["cmux", "cloud-v2-bridge"]],
            "gemini": ["argv": ["gemini", "--experimental-acp"], "probeError": "Gemini API key is missing"],
            "unii": ["argv": ["acpmux", "uniichat-agent"], "probeError": "not signed in to uniichat.com"],
        ]
        #expect(AgentHarnessCenter.chiefEngines(in: harnesses) == ["opencode", "pi", "unii"])
    }

    /// The Chief card checks a new harness with the doctor, which speaks ACP to the command; Codex's
    /// app-server is run through acpmux's bridge, so the doctor's session/new always failed and every
    /// switch to Codex reverted. A protocol mismatch alone passes when acpmux's own probe found no
    /// error; any other failure, or a failed probe, still does not.
    @Test func codexsAppServerPassesTheChiefCheckOnItsProbe() {
        let mismatch: JSONValue = ["ok": false, "steps": [
            ["name": "launch", "ok": true, "status": "pass"],
            ["name": "session", "ok": false, "status": "fail", "reason": "harness_protocol_mismatch"],
        ]]
        let probed: JSONValue = ["argv": ["/usr/local/bin/codex", "app-server"]]
        #expect(AgentHarnessCenter.chiefCheckPassed(mismatch, profile: probed))
        #expect(!AgentHarnessCenter.chiefCheckPassed(mismatch, profile: ["argv": ["codex", "app-server"], "probeError": "not signed in"]))
        #expect(!AgentHarnessCenter.chiefCheckPassed(mismatch, profile: nil))
        let signedOut: JSONValue = ["ok": false, "steps": [
            ["name": "session", "ok": false, "status": "fail", "detail": "UniiChat: not signed in"],
        ]]
        #expect(!AgentHarnessCenter.chiefCheckPassed(signedOut, profile: ["argv": ["acpmux", "uniichat-agent"]]))
        #expect(AgentHarnessCenter.chiefCheckPassed(["ok": true, "steps": []], profile: nil))
    }
}
