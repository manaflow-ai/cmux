import Testing
@testable import CmuxNextAgentPane

struct AgentPaneVideoPosterTests {
    @Test func posterTargetSideKeepsUltraWideSharpAndNeverUpscales() {
        #expect(AgentPaneVideoInfo.posterTargetSide(width: 1280, height: 720) == 768)
        #expect(AgentPaneVideoInfo.posterTargetSide(width: 2010, height: 134) == 2010)
        #expect(AgentPaneVideoInfo.posterTargetSide(width: 3840, height: 120) == 2048)
        #expect(AgentPaneVideoInfo.posterTargetSide(width: 320, height: 180) == 320)
    }
}
