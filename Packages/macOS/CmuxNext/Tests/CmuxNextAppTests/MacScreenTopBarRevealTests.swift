@testable import CmuxNextMacScreen
import Testing

/// Leo 2026-11-29: "idk how to get the top bar to appear when i want it". The default reveal is every way back.
@MainActor @Suite
struct MacScreenTopBarRevealTests {
    @Test func defaultIsBestOfAll() {
        #expect(MacScreenTunables.topBarReveal.defaultValue == .best)
        let best = MacScreenTopBarReveal.best.rules
        #expect(best.autoHide && best.handle && best.pin && best.releaseReveals && best.leaveApart)
    }

    @Test func variantsAreDistinct() {
        #expect(!MacScreenTopBarReveal.shown.rules.autoHide)
        #expect(MacScreenTopBarReveal.handle.rules.handle && !MacScreenTopBarReveal.handle.rules.pin)
        #expect(MacScreenTopBarReveal.pin.rules.pin && MacScreenTopBarReveal.pin.rules.releaseReveals)
        let fade = MacScreenTopBarReveal.fade.rules
        #expect(fade.autoHide && !fade.handle && !fade.pin && !fade.releaseReveals && !fade.leaveApart)
    }
}
