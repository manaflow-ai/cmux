#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Testing
@testable import CmuxMobileLive

/// Why (+) makes no tab, read from the link alone (Aziz, 2026-12-09: the + stays shown and a tap
/// says why). Every reason is physical: no link, the Mac offline, a redial, the list not served.
struct NewTabBlockTests {
    @Test func eachLinkPhaseSaysItsReason() {
        let block = LiveWorkspaceCreationBackend.newTabBlock(linkedHere:phase:)
        #expect(block(true, .connecting(.wireGuard, attempt: 1)) == .reconnecting)
        #expect(block(true, .waiting(.wireGuard, attempt: 2, reason: "timed out", retryIn: .seconds(2))) == .reconnecting)
        let offline = LinkController.reason(LinkError(code: "offline", message: ""))
        #expect(block(true, .waiting(.wireGuard, attempt: 2, reason: offline, retryIn: .seconds(2))) == .offline)
        #expect(block(true, .macOffline) == .offline)
        // The link is up but the Mac's list isn't served yet.
        #expect(block(true, .connected(.wireGuard, .direct, rttMillis: 4)) == .loading)
        #expect(block(true, .signedOut) == .signedOut)
        #expect(block(true, .idle) == .notConnected)
        // The link serves another Mac (or none): this one isn't connected.
        #expect(block(false, .connected(.wireGuard, .direct, rttMillis: 4)) == .notConnected)
    }
}
#endif
