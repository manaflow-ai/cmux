@testable import CmuxTabsKit
import CoreGraphics
import Testing

struct StripPagingTests {
    /// Chips of 176, 75 and 150 pt, 10 pt apart, on a 362 pt strip whose anchor (the screen's
    /// center) is 181 pt in.
    private let paging = StripPaging(widths: [176, 75, 150], gap: 10, anchor: 181, viewport: 362)

    @Test func firstPageIsOffsetZeroAndEachChipCentersOnTheAnchor() {
        #expect(paging.offset(0) == 0)
        for i in 0..<paging.count {
            #expect(abs(paging.center(i) - paging.offset(i) - paging.anchor) < 0.001)
        }
        // The last page is the end of the row.
        #expect(abs(paging.offset(2) - (paging.contentWidth - paging.viewport)) < 0.001)
    }

    /// A tap finds the chip under it wherever the row sits; the gap splits between its two chips.
    @Test func indexAtAPointIsTheChipUnderIt() {
        for page in 0..<paging.count {
            let x = paging.offset(page)
            // The chip on the anchor is the page's own.
            #expect(paging.index(at: paging.anchor, offset: x) == page)
            for i in 0..<paging.count {
                let center = paging.center(i) - x
                #expect(paging.index(at: center, offset: x) == i)
                #expect(paging.index(at: center - paging.widths[i] / 2 + 1, offset: x) == i)
                #expect(paging.index(at: center + paging.widths[i] / 2 - 1, offset: x) == i)
            }
        }
        // The gap between chips 0 and 1 at offset 0 (5 pt each side of its middle).
        let gapMid = paging.center(0) + 176 / 2 + 5
        #expect(paging.index(at: gapMid, offset: 0) == 1)
        #expect(paging.index(at: gapMid - 0.5, offset: 0) == 0)
        // Past either end of the row: no chip.
        #expect(paging.index(at: paging.leadingPad - 6, offset: 0) == nil)
        let last = paging.offset(2)
        #expect(paging.index(at: paging.center(2) - last + 75 + 6, offset: last) == nil)
    }

    @Test func positionIsFractionalBetweenPages() {
        #expect(paging.position(offset: paging.offset(1)) == 1)
        let mid = (paging.offset(1) + paging.offset(2)) / 2
        #expect(abs(paging.position(offset: mid) - 1.5) < 0.001)
        // Rubber-banding before the first page and past the last.
        #expect(paging.position(offset: -20) < 0)
        #expect(paging.position(offset: paging.offset(2) + 20) > 2)
    }

    /// A page swipe moves the strip with the page (`PagedTabStrip.follow`): the offset of a
    /// fractional page is the inverse of `position(offset:)`, and the row stops at its ends while
    /// the page rubber-bands past the first or the last tab.
    @Test func offsetAtAPositionIsThePositionsInverse() {
        for i in 0..<paging.count { #expect(paging.offset(atPosition: CGFloat(i)) == paging.offset(i)) }
        for position: CGFloat in [0.25, 0.5, 1.1, 1.75] {
            #expect(abs(paging.position(offset: paging.offset(atPosition: position)) - position) < 0.001)
            #expect(abs(panes.position(offset: panes.offset(atPosition: position)) - position) < 0.001)
        }
        #expect(paging.offset(atPosition: -0.4) == paging.offset(0))
        #expect(paging.offset(atPosition: 2.6) == paging.offset(2))
        #expect(paging.offset(atPosition: .nan) == 0)
        #expect(StripPaging(widths: [], gap: 10, anchor: 181, viewport: 362).offset(atPosition: 1) == 0)
    }

    /// The one highlight wraps the chip in the middle: a chip's width on its page, the blend of
    /// two chips' widths between their pages, and never wider than the end chips past an end.
    @Test func highlightTakesTheMiddleChipsWidth() {
        #expect(paging.highlightWidth(position: 0) == 176)
        #expect(paging.highlightWidth(position: 1) == 75)
        #expect(paging.highlightWidth(position: 2) == 150)
        #expect(abs(paging.highlightWidth(position: 0.5) - 125.5) < 0.001)
        #expect(paging.highlightWidth(position: -0.3) == 176)
        #expect(paging.highlightWidth(position: 2.4) == 150)
    }

    @Test func releasePagesAtMostOneChip() {
        // A fling far past two pages still turns one.
        #expect(paging.target(start: 0, projected: paging.offset(2) + 400, velocity: 3000) == 1)
        #expect(paging.target(start: 2, projected: -400, velocity: -3000) == 1)
        // A slow release under half way springs back; past half way pages.
        let quarter = paging.offset(0) + (paging.offset(1) - paging.offset(0)) * 0.25
        #expect(paging.target(start: 0, projected: quarter, velocity: 0) == 0)
        let threeQuarters = paging.offset(0) + (paging.offset(1) - paging.offset(0)) * 0.75
        #expect(paging.target(start: 0, projected: threeQuarters, velocity: 0) == 1)
        // Never before the first page or past the last.
        #expect(paging.target(start: 0, projected: -300, velocity: -3000) == 0)
        #expect(paging.target(start: 2, projected: 900, velocity: 3000) == 2)
    }

    @Test func oneChipCentersAndStays() {
        let one = StripPaging(widths: [90], gap: 10, anchor: 181, viewport: 362)
        #expect(one.offset(0) == 0)
        #expect(one.leadingPad == 136)
        #expect(one.target(start: 0, projected: 50, velocity: 2000) == 0)
    }

    @Test func theRowStopsAtEitherEnd() {
        #expect(StripPaging.clamp(50, low: 0, high: 100) == 50)
        #expect(StripPaging.clamp(-100, low: 0, high: 100) == 0)
        #expect(StripPaging.clamp(200, low: 0, high: 100) == 100)
    }

    @Test func aChipLeavesRoomForItsNeighbors() {
        // A 258 pt strip (iPhone 17 Pro): a neighbor shows 36 pt on each side.
        #expect(StripPaging.chipMaxWidth(viewport: 258, gap: 10, cap: 200) == 166)
        #expect(StripPaging.chipMaxWidth(viewport: 600, gap: 10, cap: 200) == 200)
    }

    // MARK: Every pane's tabs

    /// Two panes: chips 0 and 1, then 2 and 3 after a 12 pt pane gap.
    private let panes = StripPaging(widths: [100, 80, 120, 90], gap: 10, anchor: 181, viewport: 362, groupGap: 12, breaks: [2])

    @Test func aPaneBreakAddsItsGapOnce() {
        let flat = StripPaging(widths: [100, 80, 120, 90], gap: 10, anchor: 181, viewport: 362)
        #expect(panes.center(1) == flat.center(1))
        #expect(panes.center(2) == flat.center(2) + 12)
        #expect(panes.center(3) == flat.center(3) + 12)
        #expect(panes.contentWidth == flat.contentWidth + 12)
        // The divider sits in the middle of the wider gap.
        let gapStart = panes.starts[1] + 80, gapEnd = panes.starts[2]
        #expect(gapEnd - gapStart == 22)
        #expect(panes.gapCenter(before: 2) == (gapStart + gapEnd) / 2)
        // Each page still centers its chip, and the last page is the end of the row.
        for i in 0..<panes.count { #expect(abs(panes.center(i) - panes.offset(i) - panes.anchor) < 0.001) }
        #expect(abs(panes.offset(3) - (panes.contentWidth - panes.viewport)) < 0.001)
        // A break at 0 or past the end means nothing.
        #expect(StripPaging(widths: [100, 80], gap: 10, anchor: 181, viewport: 362, groupGap: 12, breaks: [0, 5]) ==
                StripPaging(widths: [100, 80], gap: 10, anchor: 181, viewport: 362, groupGap: 12))
    }

    @Test func positionCrossesAPaneBreak() {
        for i in 0..<panes.count { #expect(abs(panes.position(offset: panes.offset(i)) - CGFloat(i)) < 0.001) }
        let mid = (panes.offset(1) + panes.offset(2)) / 2
        #expect(abs(panes.position(offset: mid) - 1.5) < 0.001)
        #expect(panes.target(start: 1, projected: panes.offset(2), velocity: 3000) == 2)
    }

    /// The strip draws only the chips in view (and a margin): a 60 tab row stays cheap.
    @Test func onlyTheChipsInViewAreDrawn() {
        let many = StripPaging(widths: Array(repeating: 90, count: 60), gap: 10, anchor: 181, viewport: 362,
                               groupGap: 12, breaks: Set(stride(from: 5, to: 60, by: 5)))
        let x = many.offset(30)
        let range = many.chips(from: x, to: x + many.viewport)
        #expect(range.contains(30))
        #expect(range.count <= 5)
        for i in range { #expect(many.starts[i] + 90 >= x && many.starts[i] <= x + many.viewport) }
        if range.lowerBound > 0 { #expect(many.starts[range.lowerBound - 1] + 90 < x) }
        if range.upperBound < 60 { #expect(many.starts[range.upperBound] > x + many.viewport) }
        #expect(many.chips(from: -500, to: -400).isEmpty)
        #expect(many.chips(from: 0, to: many.contentWidth) == 0..<60)
        // Every page of a long row maps back to itself.
        for i in stride(from: 0, to: 60, by: 7) { #expect(abs(many.position(offset: many.offset(i)) - CGFloat(i)) < 0.001) }
    }

    /// A tap finds the chip under it across a pane's divider: each chip owns its width and half
    /// of each gap beside it, the wider pane gap splitting at the divider; nothing past an end.
    @Test func aTapFindsTheChipUnderItAcrossPanes() {
        for i in 0..<panes.count {
            #expect(panes.index(at: panes.starts[i], offset: 0) == i)
            #expect(panes.index(at: panes.center(i), offset: 0) == i)
            #expect(panes.index(at: panes.starts[i] + panes.widths[i], offset: 0) == i)
        }
        // The pane gap (10 + 12 pt) splits at the divider.
        let divider = panes.gapCenter(before: 2)
        #expect(panes.index(at: divider - 0.5, offset: 0) == 1)
        #expect(panes.index(at: divider, offset: 0) == 2)
        #expect(panes.index(at: panes.starts[2] - 10, offset: 0) == 2)
        #expect(panes.index(at: panes.starts[0] - 6, offset: 0) == nil)
        #expect(panes.index(at: panes.contentWidth + 10, offset: 0) == nil)
        #expect(StripPaging(widths: [], gap: 10, anchor: 181, viewport: 362).index(at: 181, offset: 0) == nil)
        // A long row with a break every 5 chips: the chip a screen and a half on, from the
        // strip's scroll offset.
        let many = StripPaging(widths: Array(repeating: 90, count: 60), gap: 10, anchor: 181, viewport: 362,
                               groupGap: 12, breaks: Set(stride(from: 5, to: 60, by: 5)))
        #expect(many.index(at: many.anchor, offset: many.offset(30)) == 30)
        #expect(many.index(at: many.anchor + 100, offset: many.offset(30)) == 31)
        #expect(many.index(at: many.anchor - 100 - 12, offset: many.offset(30)) == 29)
    }

    /// The New Tab chip (the last chip) is held at the trailing edge with `peek` points in view while
    /// the row has not brought it in (Aziz, 2026-12-04), never over the chip in the middle, and rides
    /// in with the row from where the row brings it in: on the last tab and on itself it is in its place.
    @Test func newTabIsHeldAtTheTrailingEdgeUntilTheRowBringsItIn() {
        // Six tabs and New Tab (96 pt) on a 258 pt strip anchored at its middle (iPhone 17 Pro).
        let widths: [CGFloat] = [166, 80, 120, 70, 90, 110, 96]
        let p = StripPaging(widths: widths, gap: 10, anchor: 129, viewport: 258)
        let peek: CGFloat = 44
        let last = widths.count - 1
        for page in 0..<last - 1 {
            let x = p.offset(page)
            let held = p.heldLastStart(offset: x, peek: peek)!
            #expect(held == max(258 - peek, 129 + widths[page] / 2 + 2), "page \(page)")
            // Clear of the current tab's chip: it keeps its width and its place.
            #expect(held >= p.center(page) - x + widths[page] / 2)
        }
        // The first tab is as wide as a chip can be (166 = 258 - 2 x (10 + 36)): New Tab is just past it.
        #expect(p.heldLastStart(offset: 0, peek: peek)! == 214)
        // On the last tab New Tab is in its place when that is nearer than the held spot.
        let onLast = p.offset(last - 1)
        #expect(p.heldLastStart(offset: onLast, peek: peek)! == min(p.starts[last] - onLast, 214))
        // On New Tab itself: centered on the anchor.
        let onNew = p.offset(last)
        #expect(abs(p.heldLastStart(offset: onNew, peek: peek)! - (129 - 96 / 2)) < 0.001)
        // Between pages the held spot never jumps: it moves less than the row does.
        var previous = p.heldLastStart(offset: 0, peek: peek)!
        for step in 1...200 {
            let x = p.offset(last) * CGFloat(step) / 200
            let now = p.heldLastStart(offset: x, peek: peek)!
            #expect(abs(now - previous) <= p.offset(last) / 200 + 0.5)
            previous = now
        }
    }

    /// One tab: New Tab is its neighbor, in its place when that shows enough of it, else held.
    @Test func newTabBesideOneTab() {
        let short = StripPaging(widths: [116, 96], gap: 10, anchor: 129, viewport: 258)
        // The sum is typed: left to itself in #expect, `129 + 58 + 10` became an Int (the failure printed
        // it as 197 and the left side as 197.0), and the two compared unequal (Xcode 27.2, step 3486eb44).
        let beside: CGFloat = 129 + 58 + 10
        #expect(short.heldLastStart(offset: 0, peek: 44) == beside)
        let long = StripPaging(widths: [166, 96], gap: 10, anchor: 129, viewport: 258)
        #expect(long.heldLastStart(offset: 0, peek: 44)! == 214)
        #expect(StripPaging(widths: [], gap: 10, anchor: 129, viewport: 258).heldLastStart(offset: 0, peek: 44) == nil)
    }

    /// Beside the current tab or held at the trailing edge, New Tab is its "+" alone: its title
    /// shows only once the strip's end no longer cuts it (App Store frames, 2026-12-05: "+ Ne"
    /// under Tabs beside "bakery-site", "+ N" beside "Claude Code").
    @Test func newTabTitleShowsOnlyOnceTheStripEndNoLongerCutsIt() {
        func title(_ p: StripPaging, _ x: CGFloat) -> CGFloat {
            p.lastTitleOpacity(offset: x, peek: 44, inset: 16, edge: 14, ramp: 16)
        }
        // iPhone 17 Pro Max (296 pt strip) and 17 Pro (258 pt); the current tab from a one-letter
        // title to the widest chip, New Tab 120 pt.
        for (viewport, anchor) in [(CGFloat(296), CGFloat(148)), (258, 129)] {
            let widest = StripPaging.chipMaxWidth(viewport: viewport, gap: 10, cap: 200)
            for current: CGFloat in [66, 143, 160, 200] {
                let p = StripPaging(widths: [min(current, widest), 120], gap: 10, anchor: anchor, viewport: viewport)
                #expect(title(p, 0) == 0, "beside a \(current) pt chip on a \(viewport) pt strip")
                #expect(title(p, p.offset(1)) == 1)
                // It fades in as the row brings the chip in, never back out.
                var previous: CGFloat = 0
                for step in 0...100 {
                    let now = title(p, p.offset(1) * CGFloat(step) / 100)
                    #expect(now >= previous)
                    previous = now
                }
            }
        }
        // Held at the trailing edge, tabs away: "+" alone.
        #expect(title(StripPaging(widths: [143, 100, 100, 120], gap: 10, anchor: 148, viewport: 296), 0) == 0)
        // A strip with room for the whole chip beside the current tab shows its title.
        #expect(title(StripPaging(widths: [143, 120], gap: 10, anchor: 400, viewport: 800), 0) == 1)
    }
}
