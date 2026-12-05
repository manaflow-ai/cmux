import Testing
@testable import CmuxMobileAgentChat

/// A stopped turn's fold reads "Stopped after", not "You stopped after": the phone's turn result does
/// not say who stopped it, and acpmux or a capacity wait ends turns too (Leo: "this wasn't an i
/// stopped case though").
struct MacTurnFoldLabelTests {
    @Test func aFailedOrStoppedTurnSaysHowItEnded() {
        #expect(MacTurnFold.label(.failed, 69_000, calls: 0) == "Failed after 1m 9s")
        #expect(MacTurnFold.label(.cancelled, 69_000, calls: 0) == "Stopped after 1m 9s")
        #expect(MacTurnFold.label(.completed, 69_000, calls: 0) == "Worked for 1m 9s")
    }
}
