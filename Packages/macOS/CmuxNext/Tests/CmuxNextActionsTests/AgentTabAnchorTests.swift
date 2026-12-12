@testable import CmuxNextActions
import Testing

/// An agent's new tab opens right after the tab its run names, not at the strip's end. Leo 2026-11-30: "you should be
/// able to open up a tab not at the rightmost part of the pane but immediately to the right of your own tab".
@Suite struct AgentTabAnchorTests {
    let own = ActionTargetRef(kind: .tab, id: "tab_agent")

    @Test(arguments: [ActionOrigin.cli, .mcp, .script])
    func anAgentsRunAnchorsOnTheTabItNames(origin: ActionOrigin) {
        #expect(ActionInvocation(target: own, origin: origin).agentTabAnchorID == "tab_agent")
    }

    @Test func aPersonsTabKeepsItsSetting() {
        #expect(ActionInvocation(target: own, origin: .user).agentTabAnchorID == nil)
    }

    @Test func besideTheCallerOrAtAPaneHasNoAnchor() {
        var beside = ActionInvocation(target: own, origin: .cli)
        beside.besideCaller = true
        #expect(beside.agentTabAnchorID == nil)
        #expect(ActionInvocation(target: ActionTargetRef(kind: .pane, id: "pane_1"), origin: .cli).agentTabAnchorID == nil)
    }
}
