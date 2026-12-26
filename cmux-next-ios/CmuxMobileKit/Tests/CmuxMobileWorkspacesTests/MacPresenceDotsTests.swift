#if os(iOS)
import Testing
import CmuxMobileDesign

/// The Teams drawer's Mac dots told online from offline by color alone (green vs grey, and the light
/// grey is 1.6:1 on white). With Differentiate Without Color on, an offline Mac is a hollow ring.
@Suite struct MacPresenceDotsTests {
    @Test func offlineIsHollowOnlyWithoutColor() {
        #expect(MacPresenceDots.isHollow(online: false, withoutColor: true))
        #expect(!MacPresenceDots.isHollow(online: false, withoutColor: false))
        #expect(!MacPresenceDots.isHollow(online: true, withoutColor: true))
        #expect(!MacPresenceDots.isHollow(online: true, withoutColor: false))
    }
}
#endif
