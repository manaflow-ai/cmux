import Testing
@testable import CmuxMobileLive

/// A refused `auth` on a live link is asked again by the phone itself (2026-11-03: the Mac's
/// "Allow iPhone to connect?" came only after a relaunch of the Mac app, 10 minutes after the
/// phone opened, because a refusal stood until someone tapped Retry).
@Suite struct PairingRetryTests {
    @Test func aMacThatWasNotReadyIsAskedAgainSoonThenEvery30Seconds() {
        for code in ["unavailable", "closed", "pairing", "busy"] {
            let delays = (0..<8).map { LinkPairing.retryDelay(after: code, attempt: $0) }
            #expect(delays == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(30), .seconds(30)])
        }
    }

    @Test func aPhoneTheMacRefusedWaitsForThePerson() {
        #expect(LinkPairing.retryDelay(after: "denied", attempt: 0) == nil)
    }

    /// A host that proved another identity (or answered for another Mac) is not asked again on the
    /// same link: the warning stays up, and a new link pairs from the start.
    @Test func aHostThatCannotProveThisMacIsNotAskedAgainOnTheSameLink() {
        for code in ["mac_identity_changed", "bad_mac_proof", "wrong_mac", "bad_request", "unpaired"] {
            #expect(LinkPairing.retryDelay(after: code, attempt: 0) == nil)
        }
    }

    /// Nobody answered in the Mac's whole wait (30 minutes): the phone does not ask again on a
    /// timer (2026-12-03: every ~2 minutes on a Mac Aziz was not using). It asks again when the
    /// person opens that Mac, or on a new link.
    @Test func anAskNobodyAnsweredIsNotRepeatedOnATimer() {
        #expect(LinkPairing.retryDelay(after: "timeout", attempt: 0) == nil)
        #expect(LinkPairing.retryDelay(after: "timeout", attempt: 5) == nil)
    }

    /// The phone outlasts the Mac's 30-minute hold, so an Allow given late still lets it in at once.
    @Test func thePhoneWaitsAsLongAsTheMacHoldsItsAsk() {
        #expect(LinkPairing.defaultApprovalTimeout >= .seconds(30 * 60))
    }

    @Test func aRateLimitedAskWaitsAMinute() {
        #expect(LinkPairing.retryDelay(after: "rate_limited", attempt: 0) == .seconds(60))
    }
}
