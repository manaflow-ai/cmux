import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import Testing

/// A chat picked from `/resume` opened in a new workspace, away from the chat it was typed in. The pick
/// takes that chat's tab; a plain search (Command-K, Show all) leaves the chat it was asked from alone.
@MainActor struct ResumeTakesTheChatsTabTests {
    private static func tab(from page: String?, resumes: Bool = false, isEmpty: Bool = false) -> String? {
        let invocation = ActionInvocation(target: page.map { ActionTargetRef(kind: .tab, id: $0) },
                                          arguments: resumes ? [AgentPaneModel.resumesHereArgument: .string("true")] : [:])
        return AgentChatsPalettePage.replacedTab(invocation, key: { "now-" + $0 }, isEmpty: { _ in isEmpty })
    }

    @Test func resumeTakesTheTabItWasTypedIn() {
        #expect(Self.tab(from: "a", resumes: true) == "now-a")
    }

    @Test func aTabWithNoChatYetTakesThePick() {
        #expect(Self.tab(from: "a", isEmpty: true) == "now-a")
    }

    @Test func aPlainSearchKeepsTheChatItWasAskedFrom() {
        #expect(Self.tab(from: "a") == nil)
        #expect(Self.tab(from: nil, resumes: true) == nil)
    }
}
