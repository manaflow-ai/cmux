#if os(iOS)
import CmuxMobileDesign
import CmuxMobileLive
import Testing
@testable import CmuxMobileShell

/// The shell's pairing banner: "Approve this iPhone on <Mac>" only while the Mac asks its person.
/// A phone the Mac only holds while it decides by itself (a paired phone reconnecting) shows the
/// link's own loading state, never the Approve banner (2026-12-09).
@Suite struct PairingBannerMappingTests {
    @Test func onlyAnAskIsAnApproveBanner() {
        #expect(ShellModel.pairingBanner(nil, identity: "m") == nil)
        #expect(ShellModel.pairingBanner(.idle, identity: "m") == nil)
        #expect(ShellModel.pairingBanner(.held(mac: "Mac Studio"), identity: "m") == nil)
        #expect(ShellModel.pairingBanner(.paired, identity: "m") == nil)
        #expect(ShellModel.pairingBanner(.waiting(mac: "Mac Studio"), identity: "m")
            == .waitingForPairing(on: "Mac Studio", identity: "m"))
        #expect(ShellModel.pairingBanner(.waitingAfterNewKeys(mac: "Mac Studio"), identity: "m")
            == .waitingForPairingAfterNewKeys(on: "Mac Studio", identity: "m"))
    }

    /// A held link still waits on pairing (its channels' own deadlines hold off), and asks nobody.
    @Test func aHeldLinkWaitsWithoutAsking() {
        let held = LinkPairing.State.held(mac: "Mac Studio")
        #expect(held.isWaiting)
        #expect(!held.asksPerson)
        #expect(LinkPairing.State.waiting(mac: "Mac Studio").asksPerson)
    }
}
#endif
