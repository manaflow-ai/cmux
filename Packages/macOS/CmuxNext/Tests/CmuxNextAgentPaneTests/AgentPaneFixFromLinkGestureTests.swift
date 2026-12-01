import Foundation
import Testing
@testable import CmuxNextAgentPane

@Suite(.serialized)
@MainActor
struct AgentPaneFixFromLinkGestureTests {
    final class Clock { var now: TimeInterval = 100 }

    @Test func launchSelectionsCannotBeSubstitutedAndTicketsExpire() throws {
        let clock = Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        let params: [String: Any] = ["url": "https://github.com/acme/widget/issues/12", "cwd": "/repo/subdir", "harness": "codex", "model": "gpt-6-astra"]
        let intent = try #require(AgentPaneGestureIntent(gestureParams: ["intent": ["method": "chat.fix_from_link", "params": params]]))
        for key in params.keys {
            gestures.record()
            let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
            var altered = params
            altered[key] = "different"
            #expect(!gestures.redeem(ticket, connection: 1, method: "chat.fix_from_link", params: altered))
            #expect(!gestures.redeem(ticket, connection: 1, method: "chat.fix_from_link", params: params))
        }
        gestures.record()
        let ticket = try #require(gestures.reserve(connection: 1, intent: intent))
        clock.now += AgentPaneUserGestures.heldPromptLifetime + 1
        #expect(!gestures.redeem(ticket, connection: 1, method: "chat.fix_from_link", params: params))
    }

}
