import Foundation
import Testing

@testable import CmuxNextAgentPane

@Suite struct AgentPaneTryAnotherApproachTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @MainActor private final class CallBox { var calls: [(Int, String)] = [] }

    @Test func decodesOnlyPositiveTurnSequences() {
        #expect(AgentPaneRequest(body: ["method": "chat.tryAnotherApproach", "params": ["throughSeq": 6]])
            == .tryAnotherApproach(.init(params: ["throughSeq": 6])!))
        #expect(AgentPaneRequest(body: ["method": "chat.tryAnotherApproach", "params": ["throughSeq": 0]])
            == .unsupported("chat.tryAnotherApproach"))
        #expect(AgentPaneRequest(body: ["method": "chat.tryAnotherApproach", "params": ["throughSeq": 6, "extra": true]])
            == .unsupported("chat.tryAnotherApproach"))
        for loose: Any in [6.5, true, "6"] {
            #expect(AgentPaneRequest(body: ["method": "chat.tryAnotherApproach", "params": ["throughSeq": loose]])
                == .unsupported("chat.tryAnotherApproach"))
        }
    }

}
