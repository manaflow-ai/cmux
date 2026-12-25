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

    /// Pair runs, 2026-12-14: the first kill -9 of the Mac's terminal daemon lists the terminal
    /// on screen under another tab id (s17, then s24) with the same views. That is not another
    /// tab becoming the page: the keyboard stays.
    @Test func theSameTabUnderAnotherIDKeepsItsKeyboard() {
        let same = TabSwitchKeyboard.takesOverViews(old: "s17", oldViewID: nil, new: "s24", newViewID: "s17")
        #expect(same)
        #expect(!TabSwitchKeyboard.leavingPageLetsGo(hadActive: true, onPage: true, editingAddress: false,
                                                     opensAddress: false, madeByNewTab: false, sameViews: same))
        // Renumbered a second time: the views are still the first id's.
        #expect(TabSwitchKeyboard.takesOverViews(old: "s24", oldViewID: "s17", new: "s31", newViewID: "s17"))
        // The Mac's tab taking over one opened here.
        #expect(TabSwitchKeyboard.takesOverViews(old: "pending-a1", oldViewID: "pending-a1", new: "s35", newViewID: "pending-a1"))
    }

    @Test func anotherTabIsStillAnotherTab() {
        #expect(!TabSwitchKeyboard.takesOverViews(old: "s17", oldViewID: nil, new: "s24", newViewID: "s24"))
        #expect(!TabSwitchKeyboard.takesOverViews(old: "s17", oldViewID: "s9", new: "s17x", newViewID: "s17"))
        #expect(!TabSwitchKeyboard.takesOverViews(old: nil, oldViewID: nil, new: "s24", newViewID: "s24"))
        #expect(!TabSwitchKeyboard.takesOverViews(old: "s17", oldViewID: nil, new: nil, newViewID: nil))
        #expect(!TabSwitchKeyboard.takesOverViews(old: "s17", oldViewID: nil, new: "s17", newViewID: "s17"))
    }
}
