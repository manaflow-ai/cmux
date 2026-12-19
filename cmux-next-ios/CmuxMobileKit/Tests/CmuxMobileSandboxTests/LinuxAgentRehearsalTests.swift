#if DEBUG
import Foundation
import Testing
@testable import CmuxMobileSandbox

/// The stand-in router's plan: each request gets the step its tool results reach, and the turn ends.
struct LinuxAgentRehearsalTests {
    @Test func theStepIsTheNumberOfToolResultsSoFar() throws {
        let body = try JSONSerialization.data(withJSONObject: ["messages": [
            ["role": "user", "content": "go"],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "a", "content": "x"]]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "b", "content": "y"]]],
        ]])
        #expect(LinuxAgentRehearsal.toolResults(in: body) == 2)
        #expect(LinuxAgentRehearsal.toolResults(in: nil) == 0)
    }

    @Test func thePlanRunsToolsThenEnds() {
        for step in 0..<3 {
            #expect(LinuxAgentRehearsal.reply(afterToolResults: step)["stop_reason"] as? String == "tool_use")
        }
        #expect(LinuxAgentRehearsal.reply(afterToolResults: 3)["stop_reason"] as? String == "end_turn")
    }

    @Test func theModelClientTakesItsReplies() async throws {
        let model = LinuxAgentModel(baseURL: URL(string: "https://rehearsal.invalid"), accessToken: { _ in "t" },
                                    session: LinuxAgentRehearsal.session())
        let (reply, _) = try await model.send(["max_tokens": .number(10), "messages": .array([])], preferred: .init())
        let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
        #expect(object?["stop_reason"] as? String == "tool_use")
    }
}
#endif
