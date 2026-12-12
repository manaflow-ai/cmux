import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import Testing

/// `PaneLayoutCommitTests`, the producers on another thread or in another process (`PaneCommitSurface`): a layout
/// change tells each one its new size in its own turn and waits for its report, for a bounded number of frame ticks. A
/// producer that is late then leaves its pane on its ground, and that ground goes with the report it still owes.
extension PaneLayoutCommitTests {
    /// A producer on another thread or in another process hears its new size in the change's turn, and the change waits
    /// for it: no frame shows the new layout before the producer reported, and the first frame tick after its report
    /// shows it. A pane the change does not resize hears nothing.
    @Test func aChangeWaitsForTheSurfacesItResizesAndShowsWhenTheyReport() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left)), right = try #require(harness.provider.surface(Self.right))

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        #expect(left.asks.count == 1 && right.asks.isEmpty, "only the resized pane's surface hears a size: \(left.asks), \(right.asks)")
        let change = try #require(left.asks.first), was = try #require(old.panes[Self.left]), will = try #require(new.panes[Self.left])
        #expect(abs(change.width - (will.width - was.width)) <= 1.02 && abs(change.height - (will.height - was.height)) <= 1.02,
                "the surface hears how much its pane's size changes: \(change), from \(was) to \(will)")
        #expect(old.isShown(by: Self.shown(screen)), "the change's own turn shows the new layout")

        #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "a change that waits asks for no more frames")
        #expect(old.isShown(by: Self.shown(screen)), "a frame tick showed the new layout before its surface reported")
        left.report()
        #expect(old.isShown(by: Self.shown(screen)), "the report showed the new layout outside a frame tick")
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "frames run on after the change showed")
        #expect(new.isShown(by: Self.shown(screen)), "the first frame tick after the report does not show the new layout")
        #expect(screen.lateSurfaceCommits == 0 && harness.root.context.hosts[Self.left]?.showsLateGround == false,
                "a surface that reported in time counts as late")
    }

    /// A producer that learns of its picture only by looking (a terminal: its renderer draws its reflow on its own
    /// thread) is asked at each frame tick at which the change still waits for it, never in the change's own turn, and
    /// a report it makes in that ask shows the change at that very tick: looking costs no tick of its own. So a split or
    /// a close shows its terminals' new text in the frame that shows their panes' new sizes (Aziz, 2026-12-07). Red
    /// before: no surface was asked, so one that reports only when asked showed at the bound, on its pane's ground.
    @Test(arguments: [1, 2])
    func aSurfaceThatReportsWhenAskedShowsTheChangeAtThatTick(ask: Int) throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        left.reportsAtAsk = ask

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        #expect(left.awaitedAsks == 0, "the surface was asked in the change's own turn, before any frame tick")
        for tick in 1..<ask {
            #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick): the change stopped asking for frames while its surface was not ready")
            #expect(old.isShown(by: Self.shown(screen)), "tick \(tick): the new layout showed before its surface reported")
            #expect(left.awaitedAsks == tick, "tick \(tick): the surface was asked \(left.awaitedAsks) times")
        }
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "frames run on after the change showed")
        #expect(left.awaitedAsks == ask, "the surface was asked \(left.awaitedAsks) times, not \(ask)")
        #expect(new.isShown(by: Self.shown(screen)), "the tick at which the surface reported does not show the new layout")
        #expect(screen.lateSurfaceCommits == 0 && harness.root.context.hosts[Self.left]?.showsLateGround == false,
                "a surface that reported when asked counts as late")
        for _ in 0..<3 { _ = harness.root.advanceFrame(PaneMotionBench.frameBudget) }
        #expect(left.awaitedAsks == ask, "a surface that reported is asked again: \(left.awaitedAsks) asks")
    }

    /// Such a producer that is still not ready at the bound is told once that the change shows now, and one that
    /// reports then (a terminal: it trails its pane with its last picture) never leaves its pane on its ground: nothing
    /// asks it after the change showed, so a report it owed then would never come.
    @Test func aSurfaceToldTheChangeShowsNowReportsAndItsPaneShowsNoGround() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        left.reportsWhenTheChangeShows = true

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        for tick in 1...ScreenContentView.commitBound {
            #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick): the change stopped asking for frames inside its bound")
            #expect(old.isShown(by: Self.shown(screen)), "tick \(tick): the new layout showed inside the bound with a surface not ready")
            #expect(left.showsNowAsks == 0, "tick \(tick): the surface was told the change shows while it still waited")
        }
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "a frame tick is asked for after the change showed at its bound")
        #expect(new.isShown(by: Self.shown(screen)), "the change did not show at the tick after its bound")
        #expect(left.showsNowAsks == 1, "the surface was told the change shows \(left.showsNowAsks) times, not once")
        #expect(screen.lateSurfaceCommits == 0 && harness.root.context.hosts[Self.left]?.showsLateGround == false,
                "a surface that reported when the change showed left its pane on its ground")
        for _ in 0..<3 { _ = harness.root.advanceFrame(PaneMotionBench.frameBudget) }
        #expect(left.showsNowAsks == 1, "a surface that reported is asked again: \(left.showsNowAsks) asks")
    }

    /// A split's new pane comes in with its picture (Aziz, 2026-12-07: "atomic with the pane resizing and introduction
    /// of new panes"): while its surface has drawn no first picture, the split waits for it as it waits for a resized
    /// pane's surface, and the first frame tick at which it is drawn shows the split, the new surface told in that
    /// step. Red before: the split showed at the tick its resized pane reported, its new pane on its ground alone.
    @Test(arguments: [1, 2])
    func aSplitWaitsForItsNewPanesFirstPicture(ticksToItsPicture: Int) throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        left.reportsAtAsk = 1

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        let added = try #require(harness.provider.surface(Self.added))
        added.awaitsFirstPicture = true
        #expect(added.asks.isEmpty, "the new pane's surface heard a size change: it had no size before: \(added.asks)")
        for tick in 1...ticksToItsPicture {
            #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick): the split stopped asking for frames while its new pane had no picture")
            #expect(old.isShown(by: Self.shown(screen)), "tick \(tick): the split showed before its new pane's first picture")
            #expect(added.shows == 0, "tick \(tick): the new pane's surface was told the split shows while it waited")
        }
        added.awaitsFirstPicture = false
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "frames run on after the split showed")
        #expect(new.isShown(by: Self.shown(screen)), "the first tick with the new pane's picture drawn does not show the split")
        #expect(added.shows == 1, "the new pane's surface was told the split shows \(added.shows) times, not once")
        #expect(screen.lateSurfaceCommits == 0, "a new pane that had its picture in time counts as late")
    }

    /// That wait is inside the split's own bound: a new pane whose first picture does not come shows at the tick after
    /// the bound, on its ground as before, and never later. A new pane that has its picture adds no tick to a split.
    @Test func aNewPaneWithNoPictureShowsAtTheSplitsBoundAndOneWithItAddsNoTick() throws {
        for waits in [true, false] {
            let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
            defer { harness.window.closeAfterTest() }
            Self.rest(harness)
            let screen = try #require(harness.screen)
            let style = harness.root.context.style
            let old = Rest(harness.model.screens, in: screen, style: style)
            let left = try #require(harness.provider.surface(Self.left))
            left.reportsAtAsk = 1

            harness.model.apply(screens: Self.pairSplit(.horizontal))
            let new = Rest(harness.model.screens, in: screen, style: style)
            harness.root.syncWithModel()
            let added = try #require(harness.provider.surface(Self.added))
            added.awaitsFirstPicture = waits
            for tick in 0..<(waits ? ScreenContentView.commitBound : 0) {
                #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick + 1): the split stopped asking for frames inside its bound")
                #expect(old.isShown(by: Self.shown(screen)), "tick \(tick + 1): the split showed inside its bound with no picture in its new pane")
            }
            #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "waits \(waits): a frame tick is asked for after the split showed")
            #expect(new.isShown(by: Self.shown(screen)), "waits \(waits): the split did not show at the tick it must")
            #expect(added.shows == 1, "waits \(waits): the new pane's surface was told the split shows \(added.shows) times, not once")
        }
    }

    /// A producer that does not report: the change shows at its bound, counted in frame ticks (the bound, then the tick
    /// that shows it), never later. That pane shows its own ground, counted as late; every other pane is whole. No frame
    /// tick runs after it. The ground goes when the producer reports, with no frame tick.
    @Test func aSurfaceThatNeverReportsShowsItsPanesGroundAtTheBound() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        // The bound is 3 frame ticks: the count is the test's own, and the product's constant must be that.
        #expect(ScreenContentView.commitBound == 3, "the commit's bound is \(ScreenContentView.commitBound) frame ticks, not 3")
        for tick in 1...3 {
            #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick): the change stopped asking for frames inside its bound")
            #expect(old.isShown(by: Self.shown(screen)), "tick \(tick): the new layout showed inside the bound with a surface not ready")
        }
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "a frame tick is asked for after the change showed at its bound")
        #expect(new.isShown(by: Self.shown(screen)), "the change did not show at the tick after its bound")
        let hosts = harness.root.context.hosts
        #expect(hosts[Self.left]?.showsLateGround == true, "the late pane does not show its ground")
        #expect(hosts[Self.right]?.showsLateGround == false && hosts[Self.added]?.showsLateGround == false, "a pane that is not late shows ground")
        #expect(screen.lateSurfaceCommits == 1, "the late pane is not counted once: \(screen.lateSurfaceCommits)")
        // The `debug.motion` sample names the late pane apart (`late`); it is one of the panes too.
        let sample = try #require(ScreenContentView.motionSample(screen), "the screen gives no trace sample")
        let ids = { (key: String) in (sample[key] ?? []).compactMap { ($0 as? [Any])?.first as? String } }
        #expect(ids("late") == [Self.left.rawValue], "the trace sample does not name the late pane apart: \(ids("late"))")
        #expect(Set(ids("panes")) == Set([Self.left, Self.right, Self.added].map(\.rawValue)), "the trace sample's panes are not the layout's: \(ids("panes"))")
        for _ in 0..<Self.frames {
            #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "a late surface keeps the frames running")
        }
        #expect(hosts[Self.left]?.showsLateGround == true, "the ground went before the surface reported")
        left.report()
        #expect(hosts[Self.left]?.showsLateGround == false, "the ground stays after the surface reported")
    }

    /// A painted producer keeps its last picture visible when its next-size report is late. The commit still lands at its
    /// bound, but the pane does not flash its opaque ground before the producer reports.
    @Test func aPaintedSurfaceKeepsItsPictureWhenItsCommitIsLate() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        left.keepsLastPicture = true

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        for tick in 1...ScreenContentView.commitBound {
            #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "tick \(tick): the late painted surface stopped the commit early")
            #expect(old.isShown(by: Self.shown(screen)), "tick \(tick): the commit showed before its bound")
        }
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "the commit kept running after its bound")
        #expect(new.isShown(by: Self.shown(screen)), "the commit did not show at its bound")
        let host = try #require(harness.root.context.hosts[Self.left])
        #expect(!host.showsLateGround, "a painted surface was covered by late ground")
        #expect(screen.lateSurfaceCommits == 0, "a painted surface counted as a late ground transition")
        left.report()
        #expect(!host.showsLateGround, "the painted surface changed to ground after reporting")
    }

    /// A held key (10 layout changes in a row, one each frame tick: zooms and splits) with a producer that never
    /// reports: the wait is the screen's, not each change's, so a change that comes while another waits gets only the
    /// ticks left.
    /// A frame shows a new layout by the tick after ``ScreenContentView/commitBound``, never later.
    @Test func aBurstOfChangesCannotPushItsFrameOutWithoutEnd() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))

        var shownAt: Int?
        for tick in 1...10 {
            // A zoom, then a split of the zoomed pane's place, and so on: each resizes the waiting pane again.
            harness.model.apply(screens: tick.isMultiple(of: 2) ? Self.pairSplit(.vertical) : Self.pairZoomed)
            harness.root.syncWithModel()
            _ = harness.root.advanceFrame(PaneMotionBench.frameBudget)
            if shownAt == nil, !old.isShown(by: Self.shown(screen)) { shownAt = tick }
        }
        let bound = ScreenContentView.commitBound
        #expect(left.asks.count >= bound + 1,
                "set-up: the producer did not hear each change of the burst: \(left.asks.count)")
        let shown = try #require(shownAt, "10 changes in a row kept the old layout on screen for 10 ticks")
        #expect(shown <= bound + 1,
                "a burst pushed the frame to tick \(shown), past the bound (\(bound) ticks) and the tick that shows it")
    }

    /// A pane that shows its ground for a late producer, whose producer then goes (its view hides): the next change
    /// that resizes the pane asks no producer and waits for none, and the pane shows its content again with that
    /// change. The ground never stays for a producer that is no longer there.
    @Test func aLatePanesGroundGoesWhenItsSurfaceIsGoneAtTheNextChange() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let left = try #require(harness.provider.surface(Self.left))
        harness.model.apply(screens: Self.pairSplit(.horizontal))
        harness.root.syncWithModel()
        for _ in 0...3 { _ = harness.root.advanceFrame(PaneMotionBench.frameBudget) }
        let host = try #require(harness.root.context.hosts[Self.left])
        try #require(host.showsLateGround, "set-up: the pane whose surface did not report shows no ground")

        // The producer goes: the pane has no surface any more.
        left.isHidden = true
        harness.model.apply(screens: Self.pair)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(PaneMotionBench.frameBudget)
        #expect(!host.showsLateGround, "the pane still shows its ground for a surface that is gone")
    }

    /// A late pane whose next resize is taken back before it shows (the close of the pane beside it, and the same split
    /// again in that wait): nothing waits for the pane, and its producer still owes a picture at the size the pane
    /// shows. The ground stays until that report, and goes with it.
    @Test func aLatePanesGroundGoesWithItsSurfacesReportAfterAResizeIsTakenBack() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let left = try #require(harness.provider.surface(Self.left))
        harness.model.apply(screens: Self.pairSplit(.horizontal))
        harness.root.syncWithModel()
        for _ in 0...3 { _ = harness.root.advanceFrame(PaneMotionBench.frameBudget) }
        let host = try #require(harness.root.context.hosts[Self.left])
        try #require(host.showsLateGround, "set-up: the pane whose surface did not report shows no ground")

        harness.model.apply(screens: Self.pair)
        harness.root.syncWithModel()
        harness.model.apply(screens: Self.pairSplit(.horizontal))
        harness.root.syncWithModel()
        Self.rest(harness)
        #expect(host.showsLateGround, "the ground went before the surface reported at the size its pane shows")
        left.report()
        #expect(!host.showsLateGround, "the ground stays after the surface reported")
    }

    /// A pane's content that is no producer itself names the producers inside it (`PaneCommitSurfaceHosting`): a change
    /// asks them and waits for them as it does for a content that is one.
    @Test func aChangeAsksAndWaitsForTheSurfacesAPanesContentNames() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, hosted: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let style = harness.root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        harness.root.syncWithModel()
        #expect(left.asks.count == 1, "the surface the content names heard \(left.asks.count) size changes")
        #expect(harness.root.advanceFrame(PaneMotionBench.frameBudget), "the change does not wait for the surface the content names")
        #expect(old.isShown(by: Self.shown(screen)), "a frame tick showed the new layout before the named surface reported")
        left.report()
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "frames run on after the change showed")
        #expect(new.isShown(by: Self.shown(screen)), "the first frame tick after the report does not show the new layout")
    }

    /// A pane whose content names another producer before the one its change asked reported: the pane's shown tab
    /// changed in the change's own turn, after the layout asked (a tab dragged out of its pane into a split of that
    /// pane: the layout is applied first, then the pane shows its next tab), and the producer that was asked hides and
    /// is never asked again. The change waits for no report its pane's content no longer names: it shows at the next
    /// frame tick, and the pane shows its content, with 0 panes counted late. Red before: the change waited its whole
    /// bound, then the pane showed its ground (1 late pane) over every tab shown in it, until a later change resized it.
    @Test func aPaneOwesNothingForASurfaceItsContentNoLongerNames() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, hosted: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let content = try #require(harness.provider.contents[Self.left] as? Hosting)
        let asked = content.inner

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: harness.root.context.style)
        harness.root.syncWithModel()
        try #require(asked.asks.count == 1, "set-up: the change asked the surface its pane's content named \(asked.asks.count) times, not once")
        // The pane shows another tab in the same turn: its content names that tab's surface, and the asked one hides.
        let next = Surface(frame: content.bounds)
        next.autoresizingMask = [.width, .height]
        content.addSubview(next)
        content.next = next
        asked.isHidden = true

        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "the change waits for a surface its pane's content no longer names")
        #expect(new.isShown(by: Self.shown(screen)), "the first frame tick does not show the new layout")
        let host = try #require(harness.root.context.hosts[Self.left])
        #expect(!host.showsLateGround, "the pane shows its ground for a surface its content no longer names")
        #expect(screen.lateSurfaceCommits == 0, "\(screen.lateSurfaceCommits) panes count as late, not 0")
        #expect(asked.awaitedAsks == 0, "the surface that left was asked at \(asked.awaitedAsks) frame ticks, not 0")
        // Its report, should it still come, changes nothing: no ground comes or goes for it.
        asked.report()
        #expect(!host.showsLateGround && screen.lateSurfaceCommits == 0, "a void report changed what the pane shows")
    }

    /// The layout asks a pane's content for its producers and walks no view tree for them: a view inside the content
    /// that the content does not name hears no size, and the change does not wait for it.
    @Test func aChangeAsksNoViewThatThePanesContentDoesNotName() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen)
        let content = try #require(harness.provider.contents[Self.left])
        let inner = Surface(frame: content.bounds)
        content.addSubview(inner)

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: harness.root.context.style)
        harness.root.syncWithModel()
        #expect(inner.asks.isEmpty, "a view inside the content that the content does not name heard a size change: \(inner.asks)")
        #expect(!harness.root.advanceFrame(PaneMotionBench.frameBudget), "the change waits for a view the content does not name")
        #expect(new.isShown(by: Self.shown(screen)), "the first frame tick does not show the new layout")
    }
}
