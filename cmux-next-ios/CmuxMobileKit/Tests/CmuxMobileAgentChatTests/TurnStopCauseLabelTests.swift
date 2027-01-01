import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The fold names what stopped a turn (`stopCause`, acpmux hub/stop_cause.rs), as the Mac's
/// turns.ts `stoppedKey` does: "You stopped after" only for the person's own Stop (Leo, 2026-12-08:
/// "it shouldnt really say "you stopped""). In his NIGHTLY a 9m 58s turn acpmux interrupted for
/// another agent's message read "You stopped after 9m 58s".
struct TurnStopCauseLabelTests {
    static let ms: Double = 598_000

    @Test(arguments: [
        ("person", "You stopped after 9m 58s"),
        ("requested", "Stopped after 9m 58s"),
        ("agent", "Stopped after 9m 58s"),
        ("stalled", "Stopped after 9m 58s"),
        ("message", "Interrupted by a message after 9m 58s"),
        ("restart", "Interrupted by restart after 9m 58s"),
        ("quit", "Interrupted by quit after 9m 58s"),
        ("moved", "Interrupted by move after 9m 58s"),
    ])
    func eachCauseReadsAsWhatStoppedIt(cause: String, label: String) {
        #expect(MacTurnFold.label(.cancelled, Self.ms, calls: 0, cause: cause) == label)
    }

    @Test func aStopThatNamesNoCauseNeverSaysYouStopped() {
        #expect(MacTurnFold.label(.cancelled, Self.ms, calls: 0) == "Stopped after 9m 58s")
    }

    @Test func aTurnARestartCutOffSaysTheRestartNotFailed() {
        #expect(MacTurnFold.label(.failed, Self.ms, calls: 0, cause: "restart") == "Interrupted by restart after 9m 58s")
        #expect(MacTurnFold.label(.failed, Self.ms, calls: 0) == "Failed after 9m 58s")
    }

    /// A past turn the agent gave no times for (`untimed`) names none; a real short one keeps its own.
    @Test @MainActor func aPastTurnWithoutTimesNamesNoNumber() throws {
        let store = AgentChatStore(source: PromptResendTests.Recorder())
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        store.apply(.batch([
            .userMessage(text: "old", promptId: "p1", turnId: "t1", attachments: [], at: at),
            .turnStarted(turnId: "t1", at: at),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: at, untimed: true),
            .userMessage(text: "short", promptId: "p2", turnId: "t2", attachments: [], at: at),
            .turnStarted(turnId: "t2", at: at),
            .turnResult(turnId: "t2", status: .completed, errorText: nil, at: at.addingTimeInterval(3)),
        ]))
        let past = try #require(store.turns.first), short = try #require(store.turns.last)
        #expect(MacTurnFold.workedMs(past) == nil)
        #expect(past.duration == nil)
        // A turn kept by an app from before `untimed` still reads.
        let kept = try JSONEncoder().encode(short)
        #expect(!String(decoding: kept, as: UTF8.self).contains("untimed"))
        #expect(try JSONDecoder().decode(AgentTurn.self, from: kept) == short)
        #expect(MacTurnFold.label(.completed, nil, calls: 0) == "Worked")
        #expect(MacTurnFold.label(.completed, nil, calls: 2) == "2 tool calls")
        #expect(MacTurnFold.label(.completed, MacTurnFold.workedMs(short), calls: 0) == "Worked for 3s")
    }

    @Test func aCompletedTurnStillWorked() {
        #expect(MacTurnFold.label(.completed, Self.ms, calls: 0, cause: "restart") == "Worked for 9m 58s")
    }
}
