#if os(iOS)
import Testing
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
}
#endif
