import CmuxConversationGeometry
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing

/// New Message's list runs under the title, To: and the message bar (Aziz, 2026-12-04: the top
/// and bottom scroll edge effect, native); its insets rest the rows between them.
@Suite struct ComposeListInsetsTests {
    /// iPhone 17 Pro sheet: the list from the sheet's top to the keyboard at 520, To: ending at 122,
    /// the message bar starting at 460.
    let list = CGRect(x: 0, y: 0, width: 402, height: 520)

    @Test func theRowsRestUnderToAndOnTheMessageBar() {
        let insets = ComposeListInsets(list: list, topBarBottom: 122, bottomBarTop: 460)
        #expect(insets.top == 122 + ComposeListInsets.gap)
        #expect(insets.bottom == 60, "the last row ends where the bar starts, so it scrolls clear of it")
    }

    /// The refusal line under To: is the top bar while it shows.
    @Test func theRefusalLineMovesTheFirstRowDown() {
        let underField = ComposeListInsets(list: list, topBarBottom: 122, bottomBarTop: 460)
        let underNotice = ComposeListInsets(list: list, topBarBottom: 160, bottomBarTop: 460)
        #expect(underNotice.top - underField.top == 38)
    }

    /// Without the message bar (a conversation under To: has its own) the rows run to the keyboard.
    @Test func withoutTheMessageBarTheRowsRunToTheKeyboard() {
        #expect(ComposeListInsets(list: list, topBarBottom: 122, bottomBarTop: nil).bottom == 0)
    }

    /// A list that starts lower than the bars (never in the sheet, but a host may lay it out so)
    /// gets no negative inset.
    @Test func insetsNeverGoNegative() {
        let low = CGRect(x: 0, y: 200, width: 402, height: 200)
        let insets = ComposeListInsets(list: low, topBarBottom: 122, bottomBarTop: 460)
        #expect(insets.top == 0)
        #expect(insets.bottom == 0)
    }
}
