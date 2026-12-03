import CoreGraphics
import Testing
@testable import CmuxMobileDesign

/// The frame-shift measure's account (verify/paged-list.md, "Frame shift"). Fleet steps
/// 506b47639ef1, 5b62e90dbe89, 7c392c159b35 and 3a7933b8d828 each failed on one frame: a cell above
/// the reader sized itself outside a layout pass (UIKit prepares cells ahead of the scroll), UIKit
/// moved the offset by the same amount to keep the reader still (the row did not move on screen),
/// and the measure took that move for the person's drag: `trail=m+86.3,d-20.0 moved=0.0
/// explained=-20.0`, a 20 pt shift no one saw.
struct PagedListShiftLedgerTests {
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

    /// Step ecc34bbc8080: a row above the reader sized 118 pt taller outside a layout pass and UIKit
    /// moved the offset 118 pt at once (`trail=m+118.0,p+118.0`). That move pays the correction, so it
    /// is not the scroll's: the pass after it holds the reader by what the scroll explains, none of it.
    @Test func uikitsImmediateCorrectionIsPaidOnce() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 4, by: 118, aboveReader: true)
        let paid = ledger.pays(118)
        #expect(paid)
        #expect(ledger.explained == 0)
        #expect(ledger.pending == 0)
        #expect(ledger.owedRows == 1)
        // The interval ends with the pass: nothing is left owed into the next frame.
        ledger.reset()
        #expect(ledger.owedRows == 0)
        let again = ledger.pays(118)
        #expect(!again)
    }

    /// A fling's own step the same way as a correction still owed, smaller than it, is the fling's:
    /// taken for part of the correction, it was never explained and the next pass undid it. A set that
    /// moves by a whole correction (all that is pending, or one row's) still pays it.
    @Test func aScrollsStepPaysOnlyAWholeCorrection() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 7, by: 74, aboveReader: true)
        ledger.sized(item: 8, by: 30, aboveReader: true)
        let step = ledger.pays(6, exactly: true)
        #expect(!step)
        let oneRow = ledger.pays(30, exactly: true)
        #expect(oneRow)
        // That row is paid: a step of the same size is the scroll's.
        let samePaid = ledger.pays(30, exactly: true)
        #expect(!samePaid)
        let rest = ledger.pays(74, exactly: true)
        #expect(rest)
        #expect(ledger.pending == 0)
    }

    /// The same once the layout announced each row's correction (`corrected` drops the row from what
    /// is owed): UIKit's set for one row still pays that row's whole correction, not taken for the
    /// person's scroll (review r6).
    @Test func aScrollsSetPaysOneAnnouncedRowsCorrection() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 7, by: 74, aboveReader: true)
        ledger.corrected(74, item: 7)
        ledger.sized(item: 8, by: 30, aboveReader: true)
        ledger.corrected(30, item: 8)
        let one = ledger.pays(74, exactly: true)
        #expect(one)
        #expect(abs(ledger.pending - 30) < 0.5)
        let again = ledger.pays(74, exactly: true)
        #expect(!again)
    }

    /// A row sized above the reader this interval, or one the layout corrected for, is one whose
    /// own top a hold must not keep (review r7); a row below the reader is not, and a sample forgets both.
    @Test func rowsSizedAboveAreKnownUntilTheIntervalEnds() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 3, by: 40, aboveReader: true)
        ledger.corrected(22, item: 9)
        ledger.sized(item: 12, by: 40, aboveReader: false)
        #expect(ledger.sizedAbove(3))
        #expect(ledger.sizedAbove(9))
        #expect(!ledger.sizedAbove(12))
        ledger.reset()
        #expect(!ledger.sizedAbove(3))
    }

    /// UIKit pays two rows' corrections in one set while an earlier row's stays owed (review r8): the
    /// set pays those two, not taken for the fling, and the earlier one stays pending.
    @Test func aScrollsSetPaysSomeRowsTogetherWhileAnotherStaysOwed() {
        var ledger = PagedListShiftLedger()
        ledger.sized(item: 1, by: 74.3, aboveReader: true)
        ledger.sized(item: 2, by: 94.3, aboveReader: true)
        ledger.sized(item: 3, by: 114.7, aboveReader: true)
        let together = ledger.pays(209, exactly: true)
        #expect(together)
        #expect(abs(ledger.pending - 74.3) < 0.5)
        let step = ledger.pays(20, exactly: true)
        #expect(!step)
        let last = ledger.pays(74.3, exactly: true)
        #expect(last)
        #expect(abs(ledger.pending) < 0.5)
    }

    /// A correction UIKit paid in its own work after a pass (settled) is paid: a later step of the
    /// same size, with another row's correction pending, is the scroll's (review r9 follow-up).
    @Test func aSettledCorrectionIsNotPaidAgain() {
        var ledger = PagedListShiftLedger()
        ledger.corrected(22, item: 10)
        ledger.settle(22)
        ledger.sized(item: 11, by: 60, aboveReader: true)
        let step = ledger.pays(22, exactly: true)
        #expect(!step)
        #expect(abs(ledger.pending - 60) < 0.5)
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
}
