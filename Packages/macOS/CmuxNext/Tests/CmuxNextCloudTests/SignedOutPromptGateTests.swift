import CmuxNextCloud
import Testing

/// When "cmux is signed out" shows (I29): once per session that ended on its own, only with a window to show it in,
/// gone when signed in again.
@Suite struct SignedOutPromptGateTests {
    @Test func showsOnceAndGoesWhenSignedInAgain() {
        var gate = SignedOutPromptGate()
        #expect(gate.next(sessionEnded: false, hasWindow: true) == .none)
        #expect(gate.next(sessionEnded: true, hasWindow: true) == .show)
        // Closed by the person or still up: never a second one for the same ended session.
        #expect(gate.next(sessionEnded: true, hasWindow: true) == .none)
        #expect(gate.next(sessionEnded: false, hasWindow: true) == .dismiss)
        #expect(gate.next(sessionEnded: false, hasWindow: true) == .none)
        // The next session that ends shows it again.
        #expect(gate.next(sessionEnded: true, hasWindow: true) == .show)
    }

    @Test func waitsForAWindow() {
        var gate = SignedOutPromptGate()
        #expect(gate.next(sessionEnded: true, hasWindow: false) == .none)
        #expect(gate.next(sessionEnded: true, hasWindow: true) == .show)
    }
}
