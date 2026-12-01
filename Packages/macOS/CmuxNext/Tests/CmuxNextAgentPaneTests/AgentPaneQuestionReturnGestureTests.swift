import CmuxNextTestSupport
import Foundation
import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Testing
@testable import CmuxNextAgentPane

@MainActor @Suite(.closesItsWindows)
struct AgentPaneQuestionReturnGestureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    @Test func newerInputRevokesTheOriginalReturnWitness() throws {
        let gestures = AgentPaneUserGestures()
        gestures.recordQuestionReturn(true)
        let first = try #require(gestures.questionReturnWitness)
        gestures.recordQuestionReturn(false)
        #expect(!gestures.consumeQuestionReturn(first))
        gestures.recordQuestionReturn(true)
        let second = try #require(gestures.questionReturnWitness)
        gestures.record()
        #expect(!gestures.consumeQuestionReturn(second))
    }

    @Test func anOrdinaryGrantAndAQuestionReturnCannotBothSpendOneGesture() throws {
        let gestures = AgentPaneUserGestures()

        // The ordinary granting path wins first (as a queued prompt or a
        // reserved ticket can), so the pending Chromium answer loses its key.
        gestures.record()
        gestures.recordQuestionReturn(true)
        let ordinaryFirst = try #require(gestures.questionReturnWitness)
        #expect(gestures.consume())
        #expect(!gestures.consumeQuestionReturn(ordinaryFirst))

        // If Chromium redeems first, it clears the ordinary grant as well.
        gestures.record()
        gestures.recordQuestionReturn(true)
        let questionFirst = try #require(gestures.questionReturnWitness)
        #expect(gestures.consumeQuestionReturn(questionFirst))
        #expect(!gestures.consume())
    }

}
