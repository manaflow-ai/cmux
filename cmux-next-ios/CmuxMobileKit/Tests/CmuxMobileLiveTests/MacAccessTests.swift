#if os(iOS)
import CmuxMobileTransport
import Testing
@testable import CmuxMobileLive

/// Setup's Connect your Mac reads each Mac's answer about this phone
/// (`LiveCoordinator.macAccess`), not only the focused Mac's pairing state.
@Suite struct MacAccessTests {
    @Test func eachPairingStateSaysWhereTheMacStands() {
        #expect(LiveCoordinator.MacAccess(.waiting(mac: "Studio")) == .asking)
        #expect(LiveCoordinator.MacAccess(.waitingAfterNewKeys(mac: "Studio")) == .asking)
        #expect(LiveCoordinator.MacAccess(.paired) == .allowed)
        #expect(LiveCoordinator.MacAccess(.denied(mac: "Studio")) == .refused)
        // A failure is not a refusal: its reason reaches the page (a changed Mac key can't be fixed
        // by asking again; review of cmux#45856).
        #expect(LiveCoordinator.MacAccess(.failed("timeout")) == .failed("timeout", canRetry: true))
        #expect(LiveCoordinator.MacAccess(.failed(LinkPairing.identityChanged)) == .failed(LinkPairing.identityChanged, canRetry: false))
        // Asking again (Retry) or not yet served: no answer, so the page says it is connecting.
        #expect(LiveCoordinator.MacAccess(.idle) == nil)
    }

    /// Connect your Mac says a refusal as a whole sentence (`refusalText` is a fragment that
    /// follows "Pairing failed: "), and offers Try Again only when asking again can help.
    @Test func aRefusalReadsAsASentence() {
        for code in ["timeout", "rate_limited", "busy", "unavailable", "something_new"] {
            guard case .failed(let text, let canRetry) = LiveCoordinator.MacAccess.failure(LinkError(code: code, message: "")) else {
                Issue.record("\(code) is a failure"); continue
            }
            #expect(text.first?.isUppercase == true, "\(code): \(text)")
            #expect(text.hasSuffix("."), "\(code): \(text)")
            #expect(!text.contains("Retry"), "the button says Try Again: \(text)")
            #expect(canRetry, "\(code)")
        }
        let compatibility = LinkError(code: "legacy-dialect", message: "CmxIrohTrustBrokerClientError")
        #expect(LinkPairing.refusalText(compatibility) == "This Mac needs a supported cmux build to pair. Update cmux on your Mac and try again.")
        #expect(LinkPairing.retryDelay(after: compatibility, attempt: 0) == nil)
        #expect(LinkPairing.retryDelay(after: "legacy-dialect", attempt: 0) == nil)
        #expect(LinkPairing.refusalText(LinkError(code: "pairing_unavailable", message: ""))
            == "This Mac needs a supported cmux build to pair. Update cmux on your Mac and try again.")
        #expect(LiveCoordinator.MacAccess.failure(compatibility)
            == .failed("This Mac needs a supported cmux build to pair. Update cmux on your Mac and try again.", canRetry: false))
        let plan = LinkError(code: "plan_required", message: "")
        #expect(LiveCoordinator.MacAccess.failure(plan)
            == .failed("iOS pairing requires a supported cmux plan. Check your plan and try again.", canRetry: false))
        // A changed Mac key fails the same proof on any link: no Try Again, only the Settings way out.
        #expect(LiveCoordinator.MacAccess.failure(LinkError(code: "mac_identity_changed", message: ""))
            == .failed(LinkPairing.identityChanged, canRetry: false))
        // Every code pairing never asks again on the same link gets no Try Again either.
        for code in ["bad_mac_proof", "wrong_mac", "bad_request", "unpaired"] {
            #expect(LinkPairing.retryDelay(after: code, attempt: 0) == nil)
            guard case .failed(let text, let canRetry) = LiveCoordinator.MacAccess.failure(LinkError(code: code, message: "")) else {
                Issue.record("\(code) is a failure"); continue
            }
            #expect(!canRetry, "\(code)")
            #expect(text.first?.isUppercase == true && text.hasSuffix("."), "\(code): \(text)")
        }
    }
}
#endif
