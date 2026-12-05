import CmuxNextActions
@testable import CmuxNextDaemonService
import Testing

/// CMUX-2251: the tabs an agent opens join that agent's group in the pane. Only a run an agent made has an owner;
/// the person's own tabs never join an agent's group.
@MainActor struct AgentTabGroupsOwnerTests {
    @Test func anAgentSessionsRunOwnsItsTabs() {
        var run = ActionInvocation(origin: .cli)
        run.callerAgentSession = "s1"
        run.callerTerminal = "t1"
        let owner = AgentTabGroups.owner(of: run)
        #expect(owner?.key == "session:s1")
        #expect(owner?.terminal == "t1")
    }

    @Test func aTerminalWithNoSessionOwnsItsTabs() {
        var run = ActionInvocation(origin: .mcp)
        run.callerTerminal = "t1"
        #expect(AgentTabGroups.owner(of: run)?.key == "terminal:t1")
    }

    @Test func thePersonsRunTheHomeChatAndAnUnnamedScriptOwnNothing() {
        var person = ActionInvocation(origin: .user)
        person.callerAgentSession = "s1"
        #expect(AgentTabGroups.owner(of: person) == nil, "a tab the person opened joined an agent's group")
        var home = ActionInvocation(origin: .cli)
        home.callerAgentSession = "s1"
        home.callerHomeChat = true
        #expect(AgentTabGroups.owner(of: home) == nil)
        #expect(AgentTabGroups.owner(of: ActionInvocation(origin: .script)) == nil)
    }

    @Test func aLongNameIsCutAndABlankOneIsNone() {
        #expect(AgentTabGroups.trimmed("  Fix the build  ") == "Fix the build")
        #expect(AgentTabGroups.trimmed(" \n ") == nil)
        let cut = AgentTabGroups.trimmed(String(repeating: "a", count: 40))
        #expect(cut?.count == AgentTabGroups.nameLimit)
        #expect(cut?.hasSuffix("…") == true)
    }
}
