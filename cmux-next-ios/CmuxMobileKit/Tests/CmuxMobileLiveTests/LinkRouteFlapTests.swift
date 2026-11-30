import CmuxMobileTransport
import Testing
@testable import CmuxMobileLive

/// A route flipping between direct and TURN on a live link is not a connection change
/// (https://github.com/manaflow-ai/cmux/issues/68902): only the diagnostics line follows it.
@Suite struct LinkRouteFlapTests {
    @Test func aRouteFlipIsOnlyDetail() {
        let direct = LinkMachine.Phase.connected(.wireGuard, .direct, rttMillis: 4)
        let turn = LinkMachine.Phase.connected(.wireGuard, .turn, rttMillis: 40)
        #expect(turn.differsOnlyInRoute(from: direct))
        #expect(!turn.differsOnlyInRoundTrip(from: direct))
        // Another transport, or leaving connected, is a real change.
        #expect(!LinkMachine.Phase.connected(.webRTC, .turn, rttMillis: nil).differsOnlyInRoute(from: direct))
        #expect(!LinkMachine.Phase.connecting(.wireGuard, attempt: 1).differsOnlyInRoute(from: direct))
        // What the person reads is the same either way.
        #expect(turn.statusLine(macName: "Mac") == direct.statusLine(macName: "Mac"))
    }
}
