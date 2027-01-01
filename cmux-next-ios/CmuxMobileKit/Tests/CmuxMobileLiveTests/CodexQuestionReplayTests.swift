import CmuxAgentQuestion
@testable import CmuxMobileAgentChat
@testable import CmuxMobileLive
import Foundation
import Testing

@MainActor
@Suite struct CodexQuestionReplayTests {
    private final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "Test", harness: "codex", agentName: "Codex",
                                          cwd: "/", workspaceTitle: "Test", macName: "Mac")
        var sent: [AgentClientIntent] = []
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) { sent.append(intent) }
    }

    private func apply(_ kind: String, _ body: String, to store: AgentChatStore) throws {
        let data = Data(#"{"dir":"mux","kind":"\#(kind)","msg":\#(body)}"#.utf8)
        let frame = try JSONDecoder().decode(JSONValue.self, from: data)
        for event in AcpmuxRecords(sessionID: "s").map(frame) { store.apply(event) }
    }

    private func start(_ store: AgentChatStore, delivery: String = "async") throws {
        try apply("user_message", #"{"turnId":"t","text":"Plan"}"#, to: store)
        try apply("permission_request", ask(delivery), to: store)
    }

    private func ask(_ delivery: String) -> String {
        #"""
        {"permissionId":"p","request":{
          "toolCall":{"toolCallId":"call","_meta":{"codexAppServer":{"question":true,"delivery":"\#(delivery)"}},
            "rawInput":{"questions":[{"id":"q0","question":"Season?","options":[{"label":"Spring"},{"label":"Summer"}]}]}},
          "options":[{"optionId":"answer","kind":"allow_once"},{"optionId":"skip","kind":"reject_once"}]}}
        """#
    }

    @Test func completionKeepsAsyncQuestionUntilItsOwnDecision() throws {
        let source = Source()
        let store = AgentChatStore(source: source)
        try start(store)
        try apply("permission_request", ask("async"), to: store)
        try apply("turn_result", #"{"turnId":"t","status":"completed"}"#, to: store)
        #expect(store.turns.last?.items.count == 1)
        #expect(source.sent.isEmpty)
        let question = try #require(store.pendingQuestion)
        var card = AgentQuestionCardState(question: question)
        guard case .submit(let answer) = card.send(.click(row: 1)) else {
            Issue.record("The second choice should submit")
            return
        }
        store.answer(question, with: answer)
        #expect(source.sent == [.answerQuestion(questionId: "p", answer: answer)])
        let reply = try question.reply(answer)
        #expect(reply.optionId == "answer")
        #expect(reply.answers == ["q0": ["answers": ["Summer"]]])
        store.apply(.clientError("Send failed"))
        #expect(store.pendingQuestion == question)
        #expect(source.sent.count == 1)

        try apply("permission_decision", #"""
        {"permissionId":"p","outcome":{"outcome":"selected","optionId":"answer",
          "_meta":{"updatedInput":{"answers":{"q0":{"answers":["Summer"]}}}}}}
        """#, to: store)
        try apply("permission_request", ask("async"), to: store)
        #expect(store.pendingQuestion == nil)
        #expect(store.turns.last?.question("p")?.state == .answered(answer))
        #expect(store.turns.last?.question("p")?.transcriptText == "Season?\n✓ Summer")
        #expect(store.turns.last?.items.count == 1)
    }

    @Test func onlyAnExplicitSkipSurvivesReplayAsSkipped() throws {
        for (outcome, skipped) in [
            (#"{"outcome":"selected","optionId":"skip"}"#, true),
            (#"{"outcome":"cancelled"}"#, false),
            (#"{"outcome":"cancelled","optionId":"skip"}"#, false),
            (#"{"outcome":"selected","optionId":"unknown"}"#, false),
        ] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try start(store)
            try apply("turn_result", #"{"turnId":"t","status":"completed"}"#, to: store)
            #expect(store.pendingQuestion != nil)
            try apply("permission_decision", #"{"permissionId":"p","outcome":\#(outcome)}"#, to: store)
            // Reconnect can replay the request and a late decision for the same id.
            try apply("permission_request", ask("async"), to: store)
            let late = skipped ? #"{"outcome":"cancelled"}"# : #"{"outcome":"selected","optionId":"skip"}"#
            try apply("permission_decision", #"{"permissionId":"p","outcome":\#(late)}"#, to: store)
            #expect(store.turns.last?.items.count == 1)
            #expect(store.pendingQuestion == nil)
            let question = try #require(store.turns.last?.question("p"))
            let data = try JSONEncoder().encode(question)
            let saved = try AgentQuestionJSON(data: data)
            #expect(saved.at("state/kind") == "cancelled")
            #expect(saved.at("state/reason") == (skipped ? .string("skipped") : nil))
            let restored = try JSONDecoder().decode(AgentQuestion.self, from: data)
            #expect(restored == question)
            #expect(restored.state == (skipped ? .skipped : .cancelled))
            #if os(iOS)
            let label = try #require(restored.state.cancellationLabel)
            #expect(label.symbol == (skipped ? "forward.end.circle" : "xmark.circle"))
            #expect(!label.title.isEmpty)
            #endif
            var card = AgentQuestionCardState(question: restored)
            #expect(card.send(.click(row: 1)) == .none)
            #expect(card.send(.submit) == .none)
            #expect(source.sent.isEmpty)
        }
    }

    @Test func skipMustBeTheOfferedBackgroundRejectOption() throws {
        for request in [ask("sync"), ask("async").replacingOccurrences(of: #""skip""#, with: #""decline""#)] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try apply("user_message", #"{"turnId":"t","text":"Plan"}"#, to: store)
            try apply("permission_request", request, to: store)
            try apply("permission_decision", #"{"permissionId":"p","outcome":{"outcome":"selected","optionId":"skip"}}"#, to: store)
            #expect(store.turns.last?.question("p")?.state == .cancelled)
            #expect(source.sent.isEmpty)
        }
    }

    @Test func blockingQuestionsAndInterruptedTurnsStillClose() throws {
        for (delivery, status) in [("sync", "completed"), ("async", "cancelled"), ("async", "failed"), ("async", "error")] {
            let source = Source()
            let store = AgentChatStore(source: source)
            try start(store, delivery: delivery)
            try apply("turn_result", #"{"turnId":"t","status":"\#(status)"}"#, to: store)
            #expect(store.turns.last?.question("p")?.state == .cancelled)
            #expect(source.sent.isEmpty)
        }
    }
}
