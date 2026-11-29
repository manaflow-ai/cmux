#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The avatar the Feed draws (`AgentAvatarMark`): each harness's symbol; the outline follows where the agent runs.
@MainActor @Suite struct AgentAvatarMarkTests {
    @Test func eachHarnessKeepsItsSymbol() {
        #expect(AgentAvatarMark.fallbackSymbol("claude") == "asterisk")
        #expect(AgentAvatarMark.fallbackSymbol("codex") == "chevron.left.forwardslash.chevron.right")
        #expect(AgentAvatarMark.fallbackSymbol("terminal") == "terminal")
        #expect(AgentAvatarMark.fallbackSymbol("lint-bot") == "sparkle")
        #expect(AgentAvatarMark.symbol("claude", side: 40)?.isSymbolImage == true)
    }

    @Test func aChatIsACircleATerminalARoundedSquare() {
        #expect(AgentAvatarMark.cornerRadius(side: 40, host: .chat) == 20)
        #expect(AgentAvatarMark.cornerRadius(side: 40, host: .terminal) == 40 * AgentAvatarMark.tileCornerShare)
    }
}
#endif
