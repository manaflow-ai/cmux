@testable import CmuxTabsKit
import Testing

/// Aziz, 2026-12-04: "when I'm focused in the browser keyboard with the shortcuts bar up, and
/// switch to terminal after that, it stays." Another tab becoming the page takes the keyboard of
/// the one that left, by every route, except where the new tab takes it itself.
struct TabSwitchKeyboardTests {
    @Test func anotherTabOnThePageTakesTheKeyboard() {
        #expect(TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: true, editingAddress: false,
                                                    opensAddress: false, madeByNewTab: false))
    }

    /// On the grid the zoom took it already (cmux#74696); the first tab has nothing to take.
    @Test func gridAndFirstTabLeaveItAlone() {
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: false, editingAddress: false,
                                                     opensAddress: false, madeByNewTab: false))
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: false, onPage: true, editingAddress: false,
                                                     opensAddress: false, madeByNewTab: false))
    }

    /// The new tab's own field takes the keyboard: no fall and rise in between (I24).
    @Test func aNewTabThatTakesTheKeyboardKeepsIt() {
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: true, editingAddress: false,
                                                     opensAddress: true, madeByNewTab: false))
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: true, editingAddress: false,
                                                     opensAddress: false, madeByNewTab: true))
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: true, editingAddress: true,
                                                     opensAddress: false, madeByNewTab: false))
    }
}
