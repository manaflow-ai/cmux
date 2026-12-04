import CmuxMobileModel
@testable import CmuxMobileAgentChat
import Foundation
import Testing

/// The phone's mock Codex chat (`codex-mock`): every kind of Codex turn through the real chat store.
@MainActor
@Suite struct MockCodexSessionTests {
    func session(_ id: String = "t-mock-1", history: Int = 0) -> MockCodexSession {
        MockCodexSession(summary: AgentSessionSummary(id: id, name: "Mock", harness: "codex-mock", agentName: "Codex (mock)",
                                                      cwd: "~", workspaceTitle: "w", macName: "m"),
                         autoTurns: false, historyTurns: history, sleep: { _ in await Task.yield() })
    }

    func events(_ steps: [MockCodexTurns.Step]) -> [AgentSessionEvent] {
        steps.flatMap { step -> [AgentSessionEvent] in
            switch step {
            case .event(let e): [e]
            case .wait: []
            case .approval(let r, let allow, _): [.permissionRequest(r)] + allow
            }
        }
    }

    func calls(_ events: [AgentSessionEvent]) -> [ACPToolCall] {
        events.compactMap { if case .update(.toolCall(let c)) = $0 { return c }; return nil }
    }

    @Test func mockAllMakesEveryKind() {
        var rng = StressRandom(seed: 1)
        let shape = MockCodexTurns.Shape.pick(&rng, prompt: "go (mock:all)")
        let (steps, error) = MockCodexTurns.steps(turnID: "t", prompt: "go", shape: shape, rng: &rng)
        #expect(error == nil)
        let all = events(steps)
        let kinds = Set(calls(all).map(\.kind))
        #expect(kinds.isSuperset(of: [.edit, .execute, .fetch]))
        #expect(all.contains { if case .update(.agentThoughtChunk) = $0 { return true }; return false })
        #expect(all.contains { if case .permissionRequest = $0 { return true }; return false })
        #expect(all.contains { if case .update(.toolCallUpdate(let u)) = $0, u.content?.contains(where: { if case .diff = $0 { return true }; return false }) == true { return true }; return false })
        #expect(all.contains { if case .update(.agentMessageChunk(let text, _)) = $0 { return text.contains("Plan") }; return false })
    }

    @Test func forcedErrorAndQuick() {
        var rng = StressRandom(seed: 2)
        let error = MockCodexTurns.Shape.pick(&rng, prompt: "x (mock:error)")
        #expect(MockCodexTurns.steps(turnID: "t", prompt: "x", shape: error, rng: &rng).error?.contains("mock") == true)
        let quick = MockCodexTurns.Shape.pick(&rng, prompt: "x mock:quick")
        #expect(calls(events(MockCodexTurns.steps(turnID: "t", prompt: "x", shape: quick, rng: &rng).steps)).isEmpty)
    }

    @Test func anApprovedTurnCompletes() async throws {
        let store = AgentChatStore(source: session())
        store.send(prompt: "push it (mock:approval)")
        while store.pendingPermission == nil { await Task.yield() }
        let permission = try #require(store.pendingPermission)
        store.respond(to: permission.request, option: permission.request.options.first)
        while store.isRunning { await Task.yield() }
        #expect(store.turns.last?.status == .completed)
    }

    @Test func aDeclinedTurnStillEnds() async throws {
        let store = AgentChatStore(source: session())
        store.send(prompt: "push it (mock:approval)")
        while store.pendingPermission == nil { await Task.yield() }
        let permission = try #require(store.pendingPermission)
        store.respond(to: permission.request, option: permission.request.options.last)
        while store.isRunning { await Task.yield() }
        #expect(store.turns.last?.status == .completed)
        #expect(store.pendingPermission == nil)
    }

    @Test func aForcedErrorFailsTheTurn() async {
        let store = AgentChatStore(source: session())
        store.send(prompt: "break (mock:error)")
        while ![.failed, .completed, .cancelled].contains(store.turns.last?.status) { await Task.yield() }
        #expect(store.turns.last?.status == .failed)
    }

    @Test func historyArrivesFinishedWithManyKinds() async {
        let store = AgentChatStore(source: session("t-mock-7", history: 40))
        while store.turns.count < 40 { await Task.yield() }
        #expect(store.turns.allSatisfy { $0.status == .completed || $0.status == .failed })
        #expect(store.turns.contains { $0.status == .failed })
        #expect(store.turns.contains { $0.changeSet?.files.isEmpty == false })
        #expect(store.pendingPermission == nil)
    }

    #if os(iOS)
    @Test func theDirectoryGivesCodexMockTabsTheMock() {
        let summary = AgentSessionSummary(id: "t-mock-2", name: "x", harness: StressMockPlan.harness, agentName: "Codex (mock)",
                                          cwd: "~", workspaceTitle: "w", macName: "m")
        #expect(AgentSessionDirectory.shared.makeSource(summary) is MockCodexSession)
        #expect(summary.harnessDisplayName == "Codex (mock)")
    }
    #endif
}
