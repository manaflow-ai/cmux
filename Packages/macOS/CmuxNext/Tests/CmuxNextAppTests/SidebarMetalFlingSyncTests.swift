import AppKit
import CmuxMetalListCore
import CmuxNextCompat
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A fling under a still pointer reaches the screen at one scroll offset per commit: the Metal rows and the list's own
/// views (the hovered row, live rows, the stuck header) move together in every frame, as today's views do.
///
/// Regression: on cmux23 (r20, n5000 over-list fling, light) frames showed the own views about 100 pt from the Metal
/// rows (two fling steps): rows drawn over each other, empty slots, no hover fill under the pointer
/// (media/sbs-mac-n5000-overlist-fling-light-r20.mp4). The views moved with every commit, and the Metal frame did not.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalFlingSyncTests {
    @Test func aFlingUnderAStillPointerShowsOneOffsetPerCommit() async throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        let list = subject.list
        let pointer = list.hoverCards.pointerLocation
        defer {
            list.hoverCards.pointerLocation = pointer
            subject.hostView.window?.close()
            SidebarMetalList.force(list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        guard Motion.canAnimate(in: list), let window = list.window, window.screen != nil else {
            print("FLINGSYNC skipped: no screen to present to here")
            if SidebarMetalFoldCurveTests.displayRequired { Issue.record("the display step's list cannot present") }
            return
        }
        SidebarMetalList.force(list, true)
        let metal = try #require(list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n5000"), "no n5000 fixture"))
        subject.scrollOffset = 0
        let bench = try #require(SidebarMetalListBenchSubject.wrapping(subject))
        let frames = ListBenchFrames(view: list)
        frames.subject = bench
        defer { frames.stop() }
        await frames.idle(0.5)

        // A still pointer over the list (the bench's POINTER=112,300 from the window's top left).
        let clip = try #require(list.enclosingScrollView?.contentView)
        let inClip = NSPoint(x: 112, y: min(300, clip.bounds.height - 20))
        let screenPoint = window.convertPoint(toScreen: clip.convert(NSPoint(x: inClip.x, y: clip.bounds.minY + inClip.y), to: nil))
        list.hoverCards.pointerLocation = { screenPoint }
        // The hover follows the still pointer as the rows move under it (`hovered` below); at rest it waits for a move.
        list.updateHover()
        await frames.idle(0.3)

        // Each frame made, by serial: its offset.
        let surface = metal.view.surface
        let tally = Tally(lost: surface.framesLost)
        let made = surface.onFrameMade
        surface.onFrameMade = { serial, frame in
            made?(serial, frame)
            tally.offsets[serial] = frame.offset
        }
        // After Core Animation's commit (order 2,000,000): what this commit put on screen, the views at the clip's offset
        // and the Metal list at its newest frame's (presented with the commit, `presentsWithTransaction`).
        let observer = MainRunLoopObserver(activities: [.beforeWaiting, .exit], order: 2_000_001, drawsNothingAfterCommit: true) { _ in
            let shown = SidebarMetalList.shownOffset(clip.bounds.minY, scale: window.backingScaleFactor)
            let views = list.rowViews.values.contains { !$0.isHidden && $0.layer?.isHidden == false }
            tally.committed(shown: shown, newest: tally.offsets[surface.frameSerial], lost: surface.framesLost,
                            deferred: surface.framesDeferred, views: views, hovered: list.hoveredKey != nil)
        }
        defer { observer.invalidate() }

        let deferred = surface.framesDeferred
        _ = bench.takeCounters()
        tally.moved = 0
        tally.lag = 0
        tally.viewLag = 0
        tally.hovered = 0
        tally.samples = []
        frames.beginRecording()
        var last: CFTimeInterval?
        var commits = 0
        await frames.drive { elapsed, timestamp in
            let dt = last.map { timestamp - $0 } ?? 0
            last = timestamp
            commits += 1
            subject.scrollOffset = min(max(0, subject.contentHeight - subject.viewportHeight), subject.scrollOffset + 6_000 * dt)
            return elapsed < 1.5
        }
        let summary = frames.endRecording()
        let taken = bench.takeCounters()
        let (moved, lag, viewLag, hovered, samples) = (tally.moved, tally.lag, tally.viewLag, tally.hovered, tally.samples)
        let flushMs = taken["metal.flushMs"] ?? 0, drawMs = taken["metal.drawMs"] ?? 0
        print("FLINGSYNC ticks=\(commits) moved=\(moved) lag=\(lag) viewLag=\(viewLag) hovered=\(hovered) "
              + "deferred=\(surface.framesDeferred - deferred) lost=\(taken["metal.framesLost"] ?? 0) "
              + "withCommit=\(taken["metal.framesWithCommit"] ?? 0) refreshMs=\(summary.refreshMs) "
              + "p95=\(summary.p95) max=\(summary.max) cpuP95=\(summary.cpuP95) cpuMax=\(summary.cpuMax) "
              + "flushMsPerTick=\(commits > 0 ? flushMs / Double(commits) : 0) drawMsPerTick=\(commits > 0 ? drawMs / Double(commits) : 0) "
              + "blank=\(summary.blankFrames) doubled=\(summary.doubledFrames) samples=\(samples)")
        #expect(moved > 20, "the fling moved the clip in only \(moved) commits")
        #expect(hovered > moved / 2, "the still pointer hovered rows in only \(hovered) of \(moved) commits")
        #expect(lag == 0, "\(lag) of \(moved) commits showed the Metal rows at another offset than the views: \(samples)")
        #expect(viewLag == 0, "\(viewLag) commits showed a row view apart from the Metal rows")
    }

    /// What each commit put on screen, counted after Core Animation's commit.
    @MainActor final class Tally {
        var offsets: [Int: Double] = [:]
        var moved = 0, lag = 0, viewLag = 0, hovered = 0
        var samples: [String] = []
        private var lastShown: Double?
        private var lost: Int

        init(lost: Int) { self.lost = lost }

        /// A commit with the views at `shown` and the newest Metal frame at `newest`: a commit that moved the views and
        /// left the Metal rows elsewhere (or lost their frame) lags.
        func committed(shown: Double, newest: Double?, lost: Int, deferred: Int, views: Bool, hovered isHovered: Bool) {
            defer { lastShown = shown }
            guard lastShown != nil, lastShown != shown else { return }
            moved += 1
            let dropped = lost > self.lost
            self.lost = lost
            if isHovered { hovered += 1 }
            guard newest != shown || dropped else { return }
            lag += 1
            if views { viewLag += 1 }
            if samples.count < 8 {
                samples.append("views=\(shown) metal=\(newest.map { "\($0)" } ?? "none") lost=\(dropped) deferred=\(deferred)")
            }
        }
    }
}
