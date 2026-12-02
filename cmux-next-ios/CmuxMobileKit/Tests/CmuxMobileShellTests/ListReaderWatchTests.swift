#if DEBUG
import CoreGraphics
@testable import CmuxMobileShell
import Testing

/// The Workspaces stress suite's measure: a frame moves the reader only when the list has been
/// still for the person and the row read in the last frame moved on screen (its move in content
/// less the offset's), or is drawn away from where it is laid out.
@Suite struct ListReaderWatchTests {
    /// Rows laid out at content `y` with their place in the list.
    private func rows(_ rows: [String: (CGFloat, Int)]) -> (String) -> (y: CGFloat, index: Int)? {
        { id in rows[id].map { (y: $0.0, index: $0.1) } }
    }

    /// `count` still frames of the reader `w9` laid out at `y`, the offset at `offset`.
    private func still(_ watch: inout ListReaderWatch, _ count: Int, y: CGFloat = 2300, index: Int = 9, offset: CGFloat = 2000) {
        for _ in 0..<count { watch.frame(personMoved: false, offset: offset, reader: "w9", laid: rows(["w9": (y, index)])) }
    }

    @Test func aStillReaderCountsEachQuietFrameAndNoShift() {
        var watch = ListReaderWatch()
        still(&watch, 8)
        // The first frames wait out the quiet window.
        #expect(watch.samples == 8 - ListReaderWatch.quietFrames)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.maxShift == 0)
    }

    @Test func aRowArrivingAboveThatSlidesTheReaderIsAShift() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        // A new workspace above it: it is the tenth row now, laid out 50 pt lower, the offset unmoved.
        still(&watch, 1, y: 2350, index: 10)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 50)
        #expect(watch.aboveChanges == 1)
    }

    @Test func aRowArrivingAboveThatTheOffsetFollowsIsNoShift() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        let before = watch.samples
        still(&watch, 1, y: 2350, index: 10, offset: 2050)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.aboveChanges == 1)
        #expect(watch.samples == before + 1)
    }

    @Test func theFingersOwnMoveAndTheFramesAfterItAreNotMeasured() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        let before = watch.samples
        // The finger moves the offset 100 pt; the next frames show it (a frame late on screen).
        watch.frame(personMoved: true, offset: 2100, reader: "w9", laid: rows(["w9": (2300, 9)]))
        still(&watch, ListReaderWatch.quietFrames, offset: 2100)
        #expect(watch.samples == before)
        // Then the list is still again: measured from where the finger left it.
        still(&watch, 2, offset: 2100)
        #expect(watch.samples == before + 2)
        #expect(watch.shiftedFrames == 0)
    }

    @Test func anInsetChangeIsUIKitsMoveNotAShift() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        let before = watch.samples
        // The search drawer opens: the inset and the offset change together (reported as moved).
        watch.frame(personMoved: true, offset: 1948, reader: "w9", laid: rows(["w9": (2300, 9)]))
        still(&watch, 4, offset: 1948)
        #expect(watch.shiftedFrames == 0)
        #expect(watch.samples == before + 4 - ListReaderWatch.quietFrames)
    }

    @Test func aResetOffsetAtRestIsAShift() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        // Nobody moved the list, yet the offset jumped (a reset to the top, a stray restore).
        still(&watch, 1, offset: 1970)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 30)
    }

    @Test func aRowDrawnAwayFromItsPlaceOnceTheOffsetIsStillIsAShift() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        // An animated apply slides it: laid out in place, drawn 12 pt lower.
        watch.frame(personMoved: false, offset: 2000, reader: "w9", laid: rows(["w9": (2300, 9)]), slide: { _ in 12 })
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 12)
    }

    @Test func aReaderThatLeftTheListIsNotMeasured() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        let before = watch.samples
        watch.frame(personMoved: false, offset: 2000, reader: "w3", laid: rows(["w3": (2100, 3)]))
        #expect(watch.samples == before)
        watch.frame(personMoved: false, offset: 2000, reader: "w3", laid: rows(["w3": (2100, 3)]))
        #expect(watch.samples == before + 1)
    }

    @Test func atTheTopNothingIsRead() {
        var watch = ListReaderWatch()
        for _ in 0..<6 { watch.frame(personMoved: false, offset: 0, reader: nil, laid: rows(["w0": (0, 0)])) }
        #expect(watch.samples == 0)
    }

    @Test func aHalfPointIsTheBar() {
        var watch = ListReaderWatch()
        still(&watch, 5)
        still(&watch, 1, y: 2300.5)
        still(&watch, 1, y: 2301.5)
        #expect(watch.shiftedFrames == 1)
        #expect(watch.maxShift == 1)
        #expect(watch.summary == "samples=\(watch.samples) shifted=1 maxShift=1.0 above=0")
    }
}
#endif
