import CmuxNextSettings
import Testing

/// `agents.guidance.*`: built-in guidance switches default off (`claude`, `codex`, `otherAgents`),
/// while `userSkills` defaults on, matching `agent_guidance.rs`.
struct AgentGuidanceSettingsTests {
    private static func snapshot(_ root: JSONValue) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    @Test func builtinGuidanceOffAndUserSkillsOnByDefault() {
        let settings = Self.snapshot(.object([:])).agentGuidance
        #expect(!settings.claude && !settings.codex && !settings.otherAgents && settings.userSkills)
    }

    @Test func eachSwitchTogglesIndependently() {
        let root: JSONValue = .object([
            "agents": .object(["guidance": .object(["codex": .bool(true), "userSkills": .bool(false)])]),
        ])
        let settings = Self.snapshot(root).agentGuidance
        #expect(!settings.claude && settings.codex && !settings.otherAgents && !settings.userSkills)
    }

    @Test func everyKeyIsInTheSchema() {
        let keys = Set(SettingsSchema.all.map(\.id))
        for key in ["agents.guidance.claude", "agents.guidance.codex", "agents.guidance.otherAgents", "agents.guidance.userSkills"] {
            #expect(keys.contains(key), "\(key)")
        }
    }
}
