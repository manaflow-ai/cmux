import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite struct RemoteTmuxAgentStatusTests {
    @Test(arguments: [
        ("claude", "working"), ("claude", "blocked"), ("claude", "idle"),
        ("codex", "working"), ("codex", "blocked"), ("codex", "idle")
    ])
    func parsesHookContract(agent: String, state: String) {
        let status = RemoteTmuxAgentStatus.parse("{\"agent\":\"\(agent)\",\"state\":\"\(state)\"}")
        #expect(status?.agent.rawValue == agent)
        #expect(status?.state.rawValue == state)
    }

    @Test(arguments: ["working", "idle"])
    func mapsPiToItsOwnSidebarSlot(state: String) throws {
        let status = try #require(RemoteTmuxAgentStatus.parse("{\"agent\":\"pi\",\"state\":\"\(state)\"}"))
        #expect(status.sidebarStatus.statusKey == "cmux.remote.agent:pi")
        #expect(status.sidebarStatus.activity == (state == "working" ? .running : .idle))
    }

    @Test(arguments: ["", "{}", "not json", "{\"agent\":\"codex\",\"state\":\"bogus\"}",
                      "{\"agent\":\"bogus\",\"state\":\"working\"}", String(repeating: "x", count: 1025)])
    func clearsMalformedOrAbsentStatus(raw: String) {
        #expect(RemoteTmuxAgentStatus.parse(raw) == nil)
    }
}
