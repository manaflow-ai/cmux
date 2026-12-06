import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The typing prewarm starts the machine whatever status the App last saw (cmux-cloud-handlers `decide::prewarm`):
/// a machine seen `paused` through Resume Machine's path, any other through a plain start. Before, only a machine
/// seen `paused` was started, and almost no prewarm reached the platform (census 2026-12-04).
@MainActor
struct AgentPaneCloudTypingPrewarmTests {
    private final class Calls {
        var resumed: [String] = []
        var started: [String] = []
    }

    private func prewarm(status: String?, answer: [String: Any]?, calls: Calls, fails: Bool = false) -> AgentPaneCloudTypingPrewarm {
        AgentPaneCloudTypingPrewarm(port: .init(
            ask: { _, _ in answer },
            facts: { _ in status.map { ["allowed": true, "loaded": true, "status": $0] } ?? ["allowed": true, "loaded": true] },
            resume: { id in if fails { throw CancellationError() }; calls.resumed.append(id) },
            start: { id in if fails { throw CancellationError() }; calls.started.append(id) }))
    }

    @Test func aMachineSeenRunningIsStartedWithoutTheResumePath() async {
        let calls = Calls()
        #expect(await prewarm(status: "running", answer: ["resume": true], calls: calls).typed("m"))
        #expect(calls.started == ["m"])
        #expect(calls.resumed.isEmpty)
    }

    @Test func aMachineSeenPausedResumesThroughResumeMachine() async {
        let calls = Calls()
        #expect(await prewarm(status: "paused", answer: ["resume": true], calls: calls).typed("m"))
        #expect(calls.resumed == ["m"])
        #expect(calls.started.isEmpty)
    }

    @Test func aSkipStartsNothing() async {
        let calls = Calls()
        #expect(await prewarm(status: "running", answer: ["resume": false, "reason": "recent"], calls: calls).typed("m") == false)
        #expect(calls.started.isEmpty && calls.resumed.isEmpty)
    }

    @Test func anOldLibraryWithoutTheRuleKeepsThePausedOnlyRule() async {
        let calls = Calls()
        #expect(await prewarm(status: "running", answer: nil, calls: calls).typed("m") == false)
        #expect(await prewarm(status: "paused", answer: nil, calls: calls).typed("m"))
        #expect(calls.resumed == ["m"] && calls.started.isEmpty)
    }

    @Test func aFailedStartAnswersFalse() async {
        let calls = Calls()
        #expect(await prewarm(status: "running", answer: ["resume": true], calls: calls, fails: true).typed("m") == false)
    }
}
