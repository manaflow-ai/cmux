import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A pull back past an end moves the band at once (Lucas 2026-12-04: "gets stuck on the +"). The band shows at most
/// `bandLimit`, but the fingers' pull out was kept unbanded up to a whole page, so a pull back waited out that
/// travel before the page or the "+" moved.
@Suite struct SpacePagerBandTests {
    static let width: CGFloat = 240

    /// The last of three spaces, pulled out a whole page past it (fingers to the left).
    static func pulledPastLast() -> SpacePager {
        var pager = SpacePager(index: 2, count: 3)
        pager.drag(by: -width, width: width)
        return pager
    }

    @Test func pullBackMovesTheBandAtOnce() {
        var pager = Self.pulledPastLast()
        let before = pager.offset
        pager.drag(by: 4, width: Self.width)
        #expect(abs((before - pager.offset) * Self.width - 4) < 0.01)
    }

    @Test func pullBackByTheBandEndsAtRest() {
        var pager = Self.pulledPastLast()
        pager.drag(by: pager.offset * Self.width, width: Self.width)
        #expect(abs(pager.raw) < 0.0001)
        #expect(pager.neighbor == nil)
    }

    @Test func pullBackPastRestGoesOnToThePreviousSpace() {
        var pager = Self.pulledPastLast()
        pager.drag(by: pager.offset * Self.width + 24, width: Self.width)
        #expect(pager.neighbor == 1)
        #expect(abs(pager.offset + 0.1) < 0.0001)
    }

    @Test func pullOutStillResists() {
        var pager = SpacePager(index: 2, count: 3)
        pager.drag(by: -24, width: Self.width)
        #expect(pager.offset < 0.1)
        #expect(pager.offset <= SpacePager.bandLimit)
    }

    @Test func dragBetweenSpacesStaysOneToOne() {
        var pager = SpacePager(index: 1, count: 3)
        pager.drag(by: -60, width: Self.width)
        pager.drag(by: 30, width: Self.width)
        #expect(abs(pager.offset - 0.125) < 0.0001)
    }

    /// The rows keep moving over the whole pull to the "+", not only its first part (Lucas 2026-12-05: "even more fluid").
    @Test func theBandKeepsGivingThroughTheWholePull() {
        var third = SpacePager(index: 2, count: 3), full = SpacePager(index: 2, count: 3)
        third.drag(by: -Self.width * 0.5, width: Self.width)
        full.drag(by: -Self.width * 1.5, width: Self.width)
        #expect(full.offset - third.offset > 0.05)
    }

    /// Fingers that catch a glide take the pages where they show (Lucas 2026-12-05: "losing focus"): between spaces
    /// 1:1, past an end at the pull that shows that band.
    @Test func caughtPagesStartWhereTheyShow() {
        #expect(SpacePager(index: 1, count: 3, showing: 0.7).offset == 0.7)
        #expect(SpacePager(index: 1, count: 3, showing: -0.4).neighbor == 0)
        let band = SpacePager(index: 2, count: 3, showing: 0.12)
        #expect(abs(band.offset - 0.12) < 0.0001)
        #expect(band.raw > 0.12)
        #expect(SpacePager(index: 0, count: 3, showing: 0).raw == 0)
    }

    /// A caught band never starts past the fingers' limit (a stale presentation once read a whole page as a band
    /// and made a space on its own).
    @Test func aCaughtBandStaysInsideThePull() {
        #expect(SpacePager(index: 2, count: 3, showing: 1).raw <= SpacePager.pullLimit)
    }

    /// Past the last space the fingers can overshoot the "+" threshold (a whole page); between spaces they stop at the next page.
    @Test func aPullPastTheLastSpaceGoesFurtherThanAPage() {
        var last = SpacePager(index: 2, count: 3)
        last.drag(by: -Self.width * 2, width: Self.width)
        #expect(last.raw == SpacePager.pullLimit)
        var middle = SpacePager(index: 1, count: 3)
        middle.drag(by: -Self.width * 2, width: Self.width)
        #expect(middle.raw == 1)
    }
}
