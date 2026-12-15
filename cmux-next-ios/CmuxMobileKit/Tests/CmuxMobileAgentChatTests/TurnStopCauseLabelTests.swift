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

    @Test func aCompletedTurnStillWorked() {
        #expect(MacTurnFold.label(.completed, Self.ms, calls: 0, cause: "restart") == "Worked for 9m 58s")
    }
}
