#if os(iOS)
import Testing
import CmuxMobileArtifacts
import CmuxMobileTerminal
@testable import CmuxMobileShell

/// A takeover keeps the placeholder's page over the live terminal's page until the live page shows
/// the Mac's screen (I24: swapped at once, the page went blank and the keyboard dropped and rose).
@MainActor @Suite struct TerminalTakeoverHoldTests {
    @Test func onlyAPageThatNeverShowedTheMacsScreenIsHeldOver() {
        #expect(TerminalTabSlot.holdsOver(replacedShowedLive: false, incomingShowsLive: false),
                "a placeholder replaced by a live terminal not drawn yet stays on top")
        #expect(!TerminalTabSlot.holdsOver(replacedShowedLive: true, incomingShowsLive: false),
                "a live page replaced (another Mac, another account) goes at once")
        #expect(!TerminalTabSlot.holdsOver(replacedShowedLive: false, incomingShowsLive: true),
                "nothing to wait for when the new page already shows its screen")
    }

    @Test func theHeldPageGoesWhenTheNewPageHasSomethingToShow() {
        #expect(TerminalTabSlot.releasesHeld(showsLiveScreen: true, keepsWarmFrame: false))
        #expect(TerminalTabSlot.releasesHeld(showsLiveScreen: false, keepsWarmFrame: true),
                "an offline Mac or a failed attach shows on the new page, not under the old one")
        #expect(!TerminalTabSlot.releasesHeld(showsLiveScreen: false, keepsWarmFrame: false))
        #expect(TerminalTabSlot.holdCap <= .seconds(3))
    }

    /// The held page fades by its own opacity and goes once the fade is over. Removed with a
    /// transition, it went in one frame at full opacity (I24 lane b8b433b9 on 17 Pro: the frame
    /// probe saw the held page and its cover pop, and in dark the new page swap in under a hitch).
    @Test func theHeldPageFadesWholeBeforeItGoes() {
        let placeholder = Self.host("placeholder")
        let live = Self.host("live")
        let slot = TerminalTabSlot(host: placeholder)
        slot.host = live
        #expect(slot.outgoing === placeholder, "the placeholder's page is held over the live one")
        #expect(!slot.outgoingFading, "a page just held shows whole")
        #expect(slot.drawn.map(ObjectIdentifier.init) == [ObjectIdentifier(live), ObjectIdentifier(placeholder)])
        slot.outgoingFading = true
        slot.host = Self.host("another")
        #expect(!slot.outgoingFading, "a new takeover starts its held page whole")
        slot.outgoingFading = true
        slot.releaseOutgoing()
        #expect(slot.outgoing == nil && !slot.outgoingFading)
        #expect(TerminalTabSlot.fadeCap >= .milliseconds(500), "a fade that never reports its end still lets the page go")
    }

    private static func host(_ title: String) -> TerminalTabHost {
        TerminalTabHost(model: TerminalModel(session: PendingTerminalSession(macName: nil), artifactSource: UnavailableArtifactSource(), title: title))
    }
}
#endif
