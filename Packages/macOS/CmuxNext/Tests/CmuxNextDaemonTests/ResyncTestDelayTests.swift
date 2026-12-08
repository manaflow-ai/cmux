import Testing
@testable import CmuxNextDaemon

/// The slow-snapshot proof knob reads only a whole number of ms above zero, and never more than its limit.
struct ResyncTestDelayTests {
    @Test func itIsOffUnlessAskedFor() {
        #expect(ResyncTestDelay.milliseconds(in: [:]) == nil)
        #expect(ResyncTestDelay.milliseconds(in: [ResyncTestDelay.variable: "0"]) == nil)
        #expect(ResyncTestDelay.milliseconds(in: [ResyncTestDelay.variable: "soon"]) == nil)
    }

    @Test func itHoldsTheAskedTimeUpToItsLimit() {
        #expect(ResyncTestDelay.milliseconds(in: [ResyncTestDelay.variable: " 600 "]) == 600)
        #expect(ResyncTestDelay.milliseconds(in: [ResyncTestDelay.variable: "999999"]) == ResyncTestDelay.limit)
    }
}
