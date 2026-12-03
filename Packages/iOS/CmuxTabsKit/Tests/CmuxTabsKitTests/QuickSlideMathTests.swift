@testable import CmuxTabsKit
import CoreGraphics
import Testing

struct QuickSlideMathTests {
    // MARK: Track (rail, scrubber)

    @Test func trackCutsItsLengthIntoEqualCells() {
        let track = QuickSlideTrack(count: 4, start: 100, length: 400)
        #expect(track.index(at: 100) == 0)
        #expect(track.index(at: 199) == 0)
        #expect(track.index(at: 200) == 1)
        #expect(track.index(at: 499) == 3)
        #expect(track.center(of: 0) == 150)
        #expect(track.center(of: 3) == 450)
    }

    @Test func pastEitherEndTheFingerKeepsTheFirstOrTheLastEntry() {
        // 40 tabs and New Tab: a slide off the end lands on New Tab, never past it.
        let track = QuickSlideTrack(count: 41, start: 0, length: 300)
        #expect(track.index(at: -80) == 0)
        #expect(track.index(at: 9_000) == 40)
        // The last tab is the cell just before New Tab.
        #expect(track.index(at: track.center(of: 39)) == 39)
    }

    @Test func everyCenterMapsBackToItsOwnEntry() {
        for count in [1, 3, 4, 12, 13, 40, 41] {
            let track = QuickSlideTrack(count: count, start: 37, length: 263)
            for i in 0..<count { #expect(track.index(at: track.center(of: i)) == i) }
        }
    }

    @Test func labelsKeepTheFirstAndTheLastWhenTheyDoNotAllFit() {
        let few = QuickSlideTrack(count: 4, start: 0, length: 400)
        #expect(few.labeled(spacing: 15) == [0, 1, 2, 3])
        let many = QuickSlideTrack(count: 41, start: 0, length: 300)
        let labels = many.labeled(spacing: 15)
        #expect(labels.first == 0)
        #expect(labels.last == 40)
        #expect(labels.count <= 21)
        #expect(labels == labels.sorted())
    }

    // MARK: Fling

    @Test func aHardThrowGoesToTheLastTabAndBackToTheFirst() {
        #expect(QuickSlideFling.target(position: 2.3, projected: 5, velocity: 1850, lastTab: 39, newTab: 40) == 39)
        #expect(QuickSlideFling.target(position: 30, projected: 25, velocity: -1850, lastTab: 39, newTab: 40) == 0)
    }

    @Test func anOrdinaryThrowStopsWhereItsProjectionDoes() {
        #expect(QuickSlideFling.target(position: 1.2, projected: 6.4, velocity: 900, lastTab: 39, newTab: 40) == 6)
        // A projection past the end never lands on New Tab by itself.
        #expect(QuickSlideFling.target(position: 37, projected: 52, velocity: 1100, lastTab: 39, newTab: 40) == 39)
    }

    @Test func aSlowReleaseOutOnNewTabOpensOne() {
        #expect(QuickSlideFling.target(position: 39.8, projected: 39.9, velocity: 40, lastTab: 39, newTab: 40) == 40)
        // No New Tab chip (the source makes no tabs): the last tab.
        #expect(QuickSlideFling.target(position: 39.8, projected: 39.9, velocity: 40, lastTab: 39, newTab: nil) == 39)
    }

    @Test func theProjectionCarriesFartherThanTheFinger() {
        // A throw toward later tabs is negative travel; the row's offset grows.
        #expect(QuickSlideFling.projectedOffset(offset: 100, predictedTravel: -200) == 100 + 200 * QuickSlideFling.carry)
    }

    // MARK: Drawer

    @Test func theDrawerFindsTheTileUnderTheFingerAndNothingOffIt() {
        let grid = QuickSlideGrid(count: 13, columns: 3, frame: CGRect(x: 12, y: 100, width: 366, height: 600), gap: 8, maxTile: 58)
        #expect(grid.rows == 5)
        #expect(grid.tileHeight == 58)
        for i in 0..<13 {
            let r = grid.tile(i)
            #expect(grid.index(at: CGPoint(x: r.midX, y: r.midY)) == i)
        }
        // The empty cells after the last tile and the space below the panel are no tile.
        let lastRow = grid.tile(12)
        #expect(grid.index(at: CGPoint(x: grid.tile(14).midX, y: lastRow.midY)) == nil)
        #expect(grid.index(at: CGPoint(x: 100, y: 100 + grid.height + 20)) == nil)
        #expect(grid.index(at: CGPoint(x: 100, y: 90)) == nil)
    }

    @Test func manyTabsShrinkTheTilesToFitThePanel() {
        let grid = QuickSlideGrid(count: 41, columns: 3, frame: CGRect(x: 12, y: 100, width: 366, height: 600), gap: 8, maxTile: 58)
        #expect(grid.rows == 14)
        #expect(grid.tileHeight < 58)
        #expect(grid.height <= 600)
        let last = grid.tile(40)
        #expect(last.maxY <= 700)
        #expect(grid.index(at: CGPoint(x: last.midX, y: last.midY)) == 40)
    }

    // MARK: Fisheye dock

    @Test func theFocusPointStaysUnderTheFocus() {
        let f = QuickSlideFisheye.make(count: 13, start: 16, length: 361)
        for focus in stride(from: CGFloat(16), through: 377, by: 9.5) {
            #expect(abs(f.position(of: focus, focus: focus) - focus) < 0.001)
        }
    }

    @Test func entriesKeepTheirOrderAndNeverOverlap() {
        for count in [3, 12, 13, 40, 41] {
            let f = QuickSlideFisheye.make(count: count, start: 16, length: 361)
            for focus in stride(from: CGFloat(0), through: 400, by: 7) {
                var previousRight = -CGFloat.infinity
                for i in 0..<count {
                    let item = f.item(i, focus: focus)
                    #expect(item.center - item.size / 2 >= previousRight - 0.5, "count \(count) focus \(focus) item \(i)")
                    previousRight = item.center + item.size / 2
                }
            }
        }
    }

    @Test func theTileUnderTheFingerIsTheLargestAndFarOnesKeepTheirSize() {
        let f = QuickSlideFisheye.make(count: 41, start: 16, length: 361)
        let focus = f.track.center(of: 20)
        let sizes = (0..<41).map { f.item($0, focus: focus).size }
        #expect(sizes.firstIndex(of: sizes.max()!) == 20)
        #expect(abs(sizes[0] - f.baseTile) < 0.001)
        #expect(sizes[20] > f.baseTile * 2.5)
    }

    @Test func theRowMovesContinuouslyWithTheFocus() {
        // A small step of the focus moves every tile by a small amount: no jumps anywhere.
        let f = QuickSlideFisheye.make(count: 13, start: 16, length: 361)
        for focus in stride(from: CGFloat(16), through: 376, by: 1) {
            for i in 0..<13 {
                let a = f.item(i, focus: focus), b = f.item(i, focus: focus + 0.5)
                #expect(abs(a.center - b.center) < 2 && abs(a.size - b.size) < 2)
            }
        }
    }

    @Test func pastTheEndsTheFocusPullsWithAQuarterOfTheFinger() {
        let f = QuickSlideFisheye.make(count: 13, start: 16, length: 361)
        let last = f.track.center(of: 12)
        #expect(f.focus(forFinger: last + 40) == last + 10)
        #expect(f.focus(forFinger: f.track.center(of: 0) - 40) == f.track.center(of: 0) - 10)
        #expect(f.focus(forFinger: 200) == 200)
    }

    @Test func manyTabsLimitTheSpreadSoTheRowMostlyFits() {
        let f = QuickSlideFisheye.make(count: 41, start: 16, length: 361)
        #expect((f.magnification - 1) * f.radius <= 0.6 * 361 + 0.001)
    }

    // MARK: Frame stats

    @Test func frameStatsSummarizeIntervalsAndHitches() {
        var s = QuickSlideFrameStats()
        for _ in 0..<98 { s.add(1.0 / 120, budget: 1.0 / 120) }
        s.add(1.0 / 60, budget: 1.0 / 120)
        s.add(0.05, budget: 1.0 / 120)
        #expect(s.intervals.count == 100)
        #expect(s.hitches == 2)
        #expect(s.summary.contains("fps 120"))
        #expect(s.summary.hasPrefix("frames 100 p50 8.3"))
        #expect(!s.summary.contains("main"))
    }

    @Test func frameStatsMainThreadAndBodies() {
        var s = QuickSlideFrameStats()
        for _ in 0..<10 { s.add(1.0 / 60, budget: 1.0 / 60) }
        for _ in 0..<9 { s.addBusy(0.004) }
        s.addBusy(0.030)
        s.bodies = ["row": 12, "card": 2]
        #expect(s.summary.contains("main p50 4.0 p95 30.0 max 30.0 over 1"))
        #expect(s.summary.hasSuffix("bodies card 2 row 12"))
    }
}
