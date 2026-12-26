import CmuxNextSettings
import Testing

/// `agents.memory.enabled`: the Agent Memory app's search uses the agent memory
/// index only when the key is `true`, nested or as one flat key, as the
/// `optchat-chief agent-memory` settings reader accepts it.
struct AgentMemoryEnabledSettingTests {
    private static func snapshot(_ root: JSONValue) -> CmuxConfigSnapshot {
        CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    @Test func offWhenUnset() {
        #expect(!Self.snapshot(.object([:])).agentMemoryEnabled)
    }

    @Test func onWhenTheKeyIsTrue() {
        #expect(Self.snapshot(.object(["agents": .object(["memory": .object(["enabled": .bool(true)])])])).agentMemoryEnabled)
    }

    @Test(arguments: [JSONValue.bool(false), .string("true"), .number(1), .null, .object([:])])
    func onlyTrueTurnsItOn(value: JSONValue) {
        #expect(!Self.snapshot(.object(["agents": .object(["memory": .object(["enabled": value])])])).agentMemoryEnabled)
    }

    /// The settings owner guards the nested key, so a flat name in the file is no setting.
    @Test func aFlatNameIsNoSetting() {
        #expect(!Self.snapshot(.object(["agents.memory.enabled": .bool(true)])).agentMemoryEnabled)
        let root: JSONValue = .object([
            "agents.memory.enabled": .bool(true),
            "agents": .object(["memory": .object(["enabled": .bool(false)])]),
        ])
        #expect(!Self.snapshot(root).agentMemoryEnabled)
    }
}
