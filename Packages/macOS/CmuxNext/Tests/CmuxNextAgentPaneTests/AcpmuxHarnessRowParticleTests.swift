import Testing
@testable import CmuxNextAgentPane

/// Particle's release gate on the app's own harness lists (Settings > Agents > Harnesses, onboarding's agents, the
/// Dock menu), which read `_acpmux/harnesses` through ``AcpmuxHarnessRow``: a Particle harness, also one the person
/// renamed (only acpmux's `particle` mark says so), leaves while the gate is closed (cmux issue
/// https://github.com/manaflow-ai/cmux/issues/82812).
@Suite struct AcpmuxHarnessRowParticleTests {
    static let reply: [String: Any] = [
        "harnesses": [
            "particle": ["kind": "acp", "displayName": "Particle-1", "family": "particle"],
            "work-models": ["kind": "acp", "family": "opencode", "particle": true],
            "codex": ["kind": "acp", "family": "codex"],
            "particles": ["kind": "acp", "family": "particles"],
        ] as [String: Any],
    ]

    @Test func particleRowsAreMarkedFromTheDaemonOrTheirName() {
        let rows = AcpmuxHarnessRow.rows(from: Self.reply)
        #expect(rows.filter(\.particle).map(\.id) == ["particle", "work-models"])
    }

    @Test func theGateHidesParticleRowsOnlyWhileClosed() {
        let rows = AcpmuxHarnessRow.rows(from: Self.reply)
        #expect(rows.filter { !$0.hiddenByReleaseGate(particleOpen: false) }.map(\.id) == ["codex", "particles"])
        #expect(rows.filter { !$0.hiddenByReleaseGate(particleOpen: true) }.map(\.id) == ["codex", "particle", "particles", "work-models"])
    }
}
