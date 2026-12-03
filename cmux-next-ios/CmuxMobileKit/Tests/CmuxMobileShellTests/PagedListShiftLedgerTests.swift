import CoreGraphics
import Testing
@testable import CmuxMobileDesign

/// The frame-shift measure's account (verify/paged-list.md, "Frame shift"). Fleet steps
/// 506b47639ef1, 5b62e90dbe89, 7c392c159b35 and 3a7933b8d828 each failed on one frame: a cell above
/// the reader sized itself outside a layout pass (UIKit prepares cells ahead of the scroll), UIKit
/// moved the offset by the same amount to keep the reader still (the row did not move on screen),
/// and the measure took that move for the person's drag: `trail=m+86.3,d-20.0 moved=0.0
/// explained=-20.0`, a 20 pt shift no one saw.
@Suite(.timeLimit(.minutes(1))) struct PagedListShiftLedgerTests {
    /// The probe's shift for an interval: how far the row moved on screen plus what the scroll explains.
    private func shift(_ ledger: PagedListShiftLedger, moved: CGFloat) -> CGFloat { moved + ledger.explained }

    @Test func uikitsCorrectionForARowAboveTheReaderIsNotTheScroll() {
        var ledger = PagedListShiftLedger()
        // Row 12, above the reader, sized 20 pt shorter than the layout had it.
        ledger.sized(item: 12, by: -20, aboveReader: true)
        // UIKit's own offset set, outside a layout pass, while the person drags: it pays that.
        let paid = ledger.pays(-20)
        if !paid { ledger.explain(-20) }
        #expect(paid)
        // The row being read stayed where it was on screen: nothing shifted.
        #expect(shift(ledger, moved: 0) == 0)
    }

    @Test func aRowBelowTheReaderTopOwesNoCorrection() {
        var ledger = PagedListShiftLedger()
        // A row that starts below the reader's top grows: the rows below it move, the reader's does not.
        ledger.sized(item: 30, by: 20, aboveReader: false)
        let paid = ledger.pays(20)
        #expect(!paid)
        #expect(ledger.pending == 0)
    }

    @Test func aSizingTheLayoutAlsoCorrectsIsOwedOnce() {
        var ledger = PagedListShiftLedger()
        // The same row's size reaches the layout too (`invalidationContext(forPreferredLayoutAttributes:)`),
        // which asks for the same correction: one move pays it, a second is the person's.
        ledger.sized(item: 12, by: 20, aboveReader: true)
        ledger.corrected(20, item: 12)
        let first = ledger.pays(20)
        let second = ledger.pays(20)
        #expect(first)
        #expect(!second)
    }

    @Test func theFingersStepStillCounts() {
        var ledger = PagedListShiftLedger()
        // A drag with no sizing in between explains its move: a row that moved with it did not shift.
        let paid = ledger.pays(8)
        #expect(!paid)
        ledger.explain(8)
        #expect(shift(ledger, moved: -8) == 0)
    }

    /// Step ecc34bbc8080: a row above the reader sized 118 pt taller outside a layout pass, UIKit
    /// moved the offset 118 pt at once, and the next pass held the reader against its cell's frame
    /// from before that move, so it corrected the same 118 pt again: the reader jumped 118 pt
    /// (`trail=m+118.0,p+118.0,c+118.0 moved=-118.0`).
    @Test func aPassAfterUIKitsCorrectionHoldsTheReaderOnce() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 4, by: 118, aboveReader: true)
        let paid = ledger.pays(118)
        #expect(paid)
        // The cells were laid out against offset 1000; UIKit's correction made it 1118.
        let held = ledger.takeDrawnOffset(1118)
        #expect(held == 1000)
        // That pass lays them out against 1118: the next one holds against the offset as it is.
        let next = ledger.takeDrawnOffset(1118)
        #expect(next == 1118)
        // A sample in between does not forget a correction no pass has laid out yet.
        ledger.sized(item: 5, by: 20, aboveReader: true)
        let again = ledger.pays(20)
        #expect(again)
        ledger.reset()
        let afterSample = ledger.takeDrawnOffset(1138)
        #expect(afterSample == 1118)
    }

    @Test func aSampleStartsTheNextIntervalEmpty() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 3, by: 20, aboveReader: true)
        ledger.explain(5)
        ledger.reset()
        #expect(ledger.explained == 0)
        #expect(ledger.pending == 0)
    }

    /// A correction the layout made in UIKit's own work after a pass, which UIKit paid there too (the
    /// layer's layout), is settled: the person's next step is theirs, not taken as UIKit paying it
    /// (review r3 of #45778, finding L8).
    @Test func aCorrectionPaidInsideTheLayersLayoutLeavesTheNextStepToThePerson() {
        var ledger = PagedListShiftLedger()
        ledger.corrected(22, item: 10)
        ledger.settle(22)
        #expect(ledger.pending == 0)
        // The finger's next step, the same way: the person's own. (`pays` mutates the ledger, so it
        // runs before the expectation: #expect cannot call a mutating member.)
        let paidByUIKit = ledger.pays(12)
        #expect(!paidByUIKit)
    }

    @Test func settlingNeverGoesPastWhatIsPendingOrTheOtherWay() {
        var ledger = PagedListShiftLedger()
        ledger.corrected(22, item: 10)
        ledger.settle(-22)
        #expect(ledger.pending == 22)
        ledger.settle(10)
        #expect(ledger.pending == 12)
        ledger.settle(40)
        #expect(ledger.pending == 0)
    }

    /// Outside pushes against the list's slide: held until a run of them shows they were the reader's,
    /// then explained, only for the interval they fell in (review r8 of #73462).
    @Test func heldPushesAreExplainedOnlyInTheirOwnInterval() {
        var ledger = PagedListShiftLedger()
        // Two pushes in one interval, then the third makes the run: all three explained.
        ledger.hold(10)
        ledger.hold(10)
        ledger.hold(10)
        ledger.explainHeld()
        #expect(shift(ledger, moved: -30) == 0)

        // (The list keeps a sampled interval open while a run is; when the app's lists, with no
        // measure, end the interval anyway, the pushes before it are no one's.)
        ledger.reset()
        ledger.hold(10)
        ledger.hold(10)
        ledger.reset()
        ledger.hold(10)
        ledger.explainHeld()
        #expect(shift(ledger, moved: -10) == 0)
        #expect(ledger.explained == 10)
    }

    /// A run that broke: its held pushes stay unexplained, measured as the shift they were.
    @Test func droppedPushesStayUnexplained() {
        var ledger = PagedListShiftLedger()
        ledger.hold(10)
        ledger.hold(10)
        ledger.dropHeld()
        ledger.explainHeld()
        #expect(ledger.explained == 0)
        #expect(shift(ledger, moved: -20) == -20)
    }

    /// A sample that waits for a push run still ends what is owed for rows that sized, as a list with
    /// no measure does at that pass; the measure's account stays open.
    @Test func closingCorrectionsKeepsTheMeasuresAccount() {
        var ledger = PagedListShiftLedger()
        ledger.hold(10)
        ledger.explain(4)
        ledger.sized(item: 3, by: 20, aboveReader: true)
        ledger.closeCorrections()
        #expect(ledger.pending == 0)
        let paid = ledger.pays(20)
        #expect(!paid)
        ledger.explainHeld()
        #expect(ledger.explained == 14)
    }
}
