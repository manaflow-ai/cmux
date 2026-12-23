import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// A row laid out again draws from its own template (`SidebarMetalTemplates`), so AppKit lays out and displays only what
/// changed in it; a long scroll keeps at most `limit` templates.
///
/// Regression: one shared template per row class took every field of each row in turn, and AppKit laid out and displayed
/// all of it for every row (60% of the Metal rows' layout in the n5000 drag profile on cmux19).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalTemplatesTests {
    typealias Run = SidebarMetalDragParityTests.Run

    init() { Motion.reduceMotionOverride = true }

    @Test func aRowLaidOutAgainDrawsFromItsOwnTemplate() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 2_000))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let before = metal.counters
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5"))
        // With its look kept, w5 would replay its recording and lay nothing out.
        metal.looks.removeAll()
        metal.rowsChanged([w5])
        metal.flush()
        _ = metal.view.surface.renderImage()
        #expect(metal.counters.templatesKept - before.templatesKept >= 1, "w5 did not draw from its own template")
        #expect(metal.counters.templatesMade == before.templatesMade, "laying w5 out again made a template")
        #expect(metal.counters.templatesRetaken == before.templatesRetaken, "laying w5 out again took another row's template")

        // A scroll through the list: the templates stay at their limit, the rows past it take the oldest ones.
        for target in stride(from: 100, through: 1_900, by: 100) {
            run.scroll(toY: try run.row(.workspace(WorkspaceID("w\(target)"))).y)
            metal.flush()
            _ = metal.view.surface.renderImage()
            #expect(metal.view.engine.lastFrame.blankRows == 0, "rows at w\(target) drew nothing")
        }
        #expect(metal.templates.count <= SidebarMetalTemplates.limit, "\(metal.templates.count) templates held")
        #expect(metal.counters.templatesRetaken > 0, "a scroll past the limit made a template for every row")
        print("METALTEMPLATES held=\(metal.templates.count) made=\(metal.counters.templatesMade) kept=\(metal.counters.templatesKept) retaken=\(metal.counters.templatesRetaken)")
    }

    /// A row a scroll brings in takes the view of a row that left, as the list's realized rows do: the shelf holds about
    /// a screen of views, not `limit`. Regression: each row brought in made a view until `limit`, the costliest frames of
    /// the n50 fling on cmux19 (CPU p95 old 14.9 ms, Metal 18.4), and every commit walked all their layers.
    @Test func aRowAScrollBringsInTakesTheViewOfARowThatLeft() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 2_000))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.matchOverscan()
        metal.flush()
        _ = metal.view.surface.renderImage()
        let first = metal.templates.count
        let made = metal.counters.templatesMade, retaken = metal.counters.templatesRetaken
        for screen in 1...3 {
            run.scroll(toY: CGFloat(screen) * 520)
            metal.flush()
            _ = metal.view.surface.renderImage()
            #expect(metal.view.engine.lastFrame.blankRows == 0, "screen \(screen) drew a row blank")
        }
        // The rows within the reach (the clip and `overscan` past each edge): at the top, no rows above it, so `first`
        // holds fewer than a scrolled list's reach.
        let clip = try #require(run.list.enclosingScrollView?.contentView.bounds, "the list has no clip")
        let reach = clip.insetBy(dx: 0, dy: -SidebarStyle.overscan)
        let inReach = run.list.displayed.rows.count(where: { run.list.frame(for: $0).intersects(reach) })
        print("METALFREE first=\(first) reach=\(inReach) held=\(metal.templates.count) "
              + "made=\(metal.counters.templatesMade - made) retaken=\(metal.counters.templatesRetaken - retaken)")
        // About a reach of views (the CI host held 30 for 25 in reach). Making a view per row brought in grew the shelf by
        // a reach per screen, past 80 here.
        #expect(metal.templates.count <= inReach + inReach / 2, "three screens grew the shelf to \(metal.templates.count) views for \(inReach) rows in reach")
        #expect(metal.counters.templatesRetaken - retaken >= first / 2, "the rows brought in made views instead of taking the ones that left")
    }

    /// The rows a scroll from the top brings in before any row leaves the reach take the spares made while the list
    /// idled, and draw as rows given new views do. Regression: each made a view and laid it out from nothing in the
    /// fling's first frames (n50 over-list fling on cmux19: 7 views made, CPU p95 old 14.0 ms, Metal 22.9).
    @Test func theRowsAScrollBringsInFirstTakeSparesMadeWhileIdle() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 50))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        func frame() -> Data? {
            metal.flush()
            return metal.view.surface.renderImage().flatMap { $0.dataProvider?.data as Data? }
        }
        metal.matchOverscan()
        _ = try #require(frame(), "the Metal list rendered no frame")
        var turns = 0
        while turns < 40, metal.stockSpare() { turns += 1 }
        #expect(metal.templates.spareCount > 0, "an idle list made no spares for the rows below the reach")
        #expect(!metal.stockSpare(), "the list still wanted spares after \(turns) idle turns")
        let made = metal.counters.templatesMade, taken = metal.templates.sparesTaken
        run.scroll(toY: SidebarMetalList.spareBand)
        let scrolled = try #require(frame(), "no frame after the scroll")
        print("METALSPARES stocked=\(turns) taken=\(metal.templates.sparesTaken - taken) made=\(metal.counters.templatesMade - made)")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "the scroll drew a row blank")
        #expect(metal.counters.templatesMade == made, "rows the scroll brought in made views with spares held")
        #expect(metal.templates.sparesTaken > taken, "no row the scroll brought in took a spare")

        metal.looks.removeAll()
        metal.lineLooks.removeAll()
        metal.templates.removeAll()
        metal.view.engine.invalidateAllRows()
        let fresh = try #require(frame(), "no frame with nothing kept")
        #expect(fresh == scrolled, "rows drawn from spares do not draw as rows given new views do")
    }

    /// A hover that moved onto a row with no view gives that row its view, which draws the row (as today's list draws
    /// its hovered row), without another realize pass of the list. Regression: the flush ran the list's whole realize
    /// pass for it, twice a frame in a fling under a still pointer (n5000 over-list fling on cmux19: 4,158 passes in
    /// 2,141 frames; old 2,361 in 2,362).
    @Test func aHoverWithNoViewTakesOneWithoutARealizePass() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5"))
        run.list.hoveredKey = nil
        metal.flush()
        try #require(run.list.rowViews[w5] == nil, "w5 had a view with no hover")
        let realizes = SidebarPerfCounters.count(.scrollRealizes)
        run.list.hoveredKey = w5
        metal.flush()
        let view = try #require(run.list.rowViews[w5], "the hovered row has no view")
        #expect(SidebarPerfCounters.count(.scrollRealizes) == realizes, "the hover's view came with a realize pass")
        _ = metal.view.surface.renderImage()
        metal.flush()
        #expect(view.layer?.isHidden == false, "the hovered row's own view does not draw it")
        #expect(metal.liveRows.contains(w5), "the hovered row is not drawn by its own view")
    }

    /// The sidebar's Metal list draws its frames on the main thread unless a bench build asks for the render thread.
    /// Regression: with the render thread, a fold on cmux23 showed no new frame for about half a second inside the fold
    /// and a pose that scrolled back to the top kept the frame from before the scroll (r19).
    @Test func theSidebarDrawsOnTheMainThreadUnlessABenchAsks() throws {
        let key = "CmuxMetalListRenderThread"
        UserDefaults.standard.removeObject(forKey: key)
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        #expect(!metal.view.surface.rendersOffMain, "the sidebar draws its Metal frames off the main thread")
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        #expect(SidebarMetalList.rendersOffMain, "a bench build's launch argument does not turn the render thread on")
    }

    /// An accessibility client's read realizes the rows' views (the same elements as today) for a while, not for good:
    /// they go once no client has read the list for `accessibilityHold`, unless VoiceOver runs.
    /// Regression: the first `accessibilityChildren()` set `realizesRows` for the life of the list (verifier pass 1,
    /// item 9), so a password manager or window tool that once read the window left Metal doing today's work too.
    @Test func anAccessibilityReadRealizesTheRowsForAWhile() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        let hold = metal.accessibilityHold
        hold.voiceOverIsOn = { false }
        metal.flush()
        let before = run.list.rowViews.count
        _ = run.list.accessibilityChildren()
        #expect(metal.realizesRows)
        #expect(run.list.rowViews.count > before, "a read made no row views to read")
        let read = try #require(hold.readAt)
        let span = SidebarMetalAccessibilityHold.hold
        #expect(!hold.release(at: read + span / 2), "the views went while the client was still reading")
        hold.voiceOverIsOn = { true }
        #expect(!hold.release(at: read + span * 3), "the views went while VoiceOver runs")
        hold.voiceOverIsOn = { false }
        #expect(hold.release(at: read + span + .seconds(1)))
        #expect(!metal.realizesRows)
        metal.flush()
        #expect(run.list.rowViews.count == before, "\(run.list.rowViews.count) row views after the hold, \(before) before the read")
    }

    /// A scroll draws its Metal frame before the turn's commit and presents it with that commit, so the Metal rows and
    /// the list's own views (the hovered and live rows, the stuck header) reach the screen in the same update.
    /// Regression: the Metal frame drew at the display link's next tick and its command buffer presented it on its own,
    /// so a fling under a still pointer showed a slot left empty and a row drawn twice (n5000 over-list fling on cmux19,
    /// r19, `media/overlist-hover-n5000-light-r19.png`).
    @Test func aScrollPresentsItsFrameWithTheTurnsCommit() throws {
        let run = Run(metal: true, height: 520, nodes: Run.fixture(loose: 400))
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        let layer = try #require(metal.view.layer as? CAMetalLayer)
        metal.drawAhead()
        let before = metal.counters.framesWithCommit
        let row = try run.row(.workspace(WorkspaceID("w200")))
        run.scroll(toY: row.y)
        #expect(metal.view.engine.needsDisplay, "the scroll made no frame due")
        // The run loop turn's end, ahead of the commit (`flushObserver`).
        metal.drawAhead()
        #expect(!metal.view.engine.needsDisplay, "the scroll's frame waits for the display link's tick")
        #expect(metal.counters.framesWithCommit > before, "the scroll's frame was not drawn in its turn")
        #expect(layer.presentsWithTransaction, "the frame is not presented with the turn's commit")
        let clip = run.scroll.contentView.bounds.minY
        #expect(metal.view.engine.lastFrame.offset == SidebarMetalList.shownOffset(clip, scale: run.window.backingScaleFactor),
                "the frame drawn in the turn is not at the clip's offset")
    }

    /// A fling under a still pointer carries the hover from row to row: each row it reaches is drawn by its own view
    /// (today's view, with today's hover look), and each row it leaves replays the look it had before. No template is
    /// laid out, no look recorded, and no row shows twice (its view over its Metal row).
    /// Regression: each row the hover reached laid a template out and recorded a hovered look once, every frame or two of
    /// the fling (n5000 over-list fling on cmux19, r19: frame p95 old 8.3, Metal 16.7 ms; CPU p95 old 6.3 to 7.4,
    /// Metal 9.1 to 9.5).
    @Test func aHoverAFlingCarriesLaysNoTemplateOut() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        func frame() {
            metal.flush()
            _ = metal.view.surface.renderImage()
            metal.flush()
        }
        run.list.hoveredKey = nil
        frame()
        let keys = (2...8).map { SidebarRowKey.workspace(WorkspaceID("w\($0)")) }
        // Each row once hovered and left, as a first pass of the pointer would: their views made, their looks kept.
        func carry(to key: SidebarRowKey?) {
            run.list.hoverFollowsScroll = true
            run.list.setHovered(key)
            run.list.hoverFollowsScroll = false
            frame()
        }
        for key in keys { carry(to: key) }
        carry(to: nil)

        let recorded = metal.counters.looksRecorded
        let templates = (metal.templates.made, metal.templates.kept, metal.templates.retaken)
        var shown: [String] = []
        for key in keys {
            carry(to: key)
            let showing = run.list.rowViews.filter { $0.value.layer?.isHidden == false }.map(\.key)
            shown.append("\(showing.count)")
            #expect(showing == [key], "with the hover on \(key), the shown views are \(showing)")
            #expect(metal.liveRows == [key], "with the hover on \(key), the live rows are \(metal.liveRows)")
            #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
        }
        print("METALHOVERFLING recorded=\(metal.counters.looksRecorded - recorded) shown=\(shown)")
        #expect(metal.counters.looksRecorded == recorded, "a hover the fling carried recorded a look")
        #expect((metal.templates.made, metal.templates.kept, metal.templates.retaken) == templates,
                "a hover the fling carried laid a template out")

        carry(to: nil)
        #expect(metal.liveRows.isEmpty, "the rows stayed live after the hover left the list")
        #expect(!run.list.rowViews.values.contains { $0.layer?.isHidden == false }, "a row view shows with no hover")
    }

    /// A hover a scroll moved under a still pointer draws as the list's views take it: at once, with no marquee, also on a
    /// view the flush makes for it after the scroll's tick (`realizeKept`), which now draws the row.
    /// Regression: a template sits on the Metal list's shelf and is configured in the Metal frame, after the scroll's
    /// tick, so its `hoverChanged` found no list and no scroll, and started a marquee (and a synchronous layout) on every
    /// row the hover crossed in a fling over the list (n5000 over-list fling, CPU p95 old 6.9 ms, Metal 10.3).
    @Test func aHoverAScrollMovedStartsNoMarquee() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = true }
        let long = String(repeating: "a title far too long for its row ", count: 3)
        let run = Run(metal: true, height: 520, nodes: Run.fixture { id, ws in if id == "w5" || id == "w6" { ws.title = long } })
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        metal.flush()
        _ = metal.view.surface.renderImage()
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5")), w6 = SidebarRowKey.workspace(WorkspaceID("w6"))

        run.list.hoverFollowsScroll = true
        run.list.hoveredKey = w5
        run.list.hoverFollowsScroll = false
        metal.flush()
        _ = metal.view.surface.renderImage()
        // The hovered row's own view draws it, made in the flush after the scroll's tick (`realizeKept`).
        let scrolled = try #require(run.list.rowViews[w5] as? WorkspaceRowView, "w5 has no view of its own")
        #expect(scrolled.isHovered, "w5's own view does not show the hover")
        #expect(!scrolled.title.isMarqueeActive, "a hover a scroll moved started the row's marquee")
        // Regression: the view was configured as a pointer's hover, so its fill faded in from clear; the row turned live
        // and showed that view, and in a fling the row under a still pointer drew blank or unlit in most frames, where
        // today's list lights it in every frame (cmux19 capture of the n5000 over-list fling, r19: 5 of 12 frames lit).
        #expect(metal.ownViewIsStill(w5, in: run.list), "the view made for a hover a scroll moved fades its hover in")

        run.list.hoveredKey = w6
        metal.flush()
        _ = metal.view.surface.renderImage()
        let pointed = try #require(run.list.rowViews[w6] as? WorkspaceRowView, "w6 has no view of its own")
        // The app lays the row out at the end of the turn, and a hover's marquee starts there (`startMarqueeAfterLayout`):
        // the title has no width before that layout.
        run.list.layoutSubtreeIfNeeded()
        pointed.layoutSubtreeIfNeeded()
        // The title must be clipped, or the check below says nothing (it sat inside `if isTruncated`, verifier pass 1).
        try #require(pointed.title.isTruncated, "w6's title fits its row: the pointer's marquee check would be vacuous")
        #expect(pointed.title.isMarqueeActive, "a pointer's own hover on a clipped title started no marquee")
    }

    /// A row drawn again as it was (the hover left it) replays its kept drawing: no template configured, and the same
    /// pixels as before the hover came. Regression: in a fling over the list each row the hover crossed laid out twice
    /// (n5000 over-list fling, CPU p95 old 6.9 ms, Metal 9.0, mostly the templates' AppKit layout and display).
    @Test func aRowTheHoverLeavesReplaysItsDrawing() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        func frame() -> Data? {
            metal.flush()
            return metal.view.surface.renderImage().flatMap { $0.dataProvider?.data as Data? }
        }
        _ = frame()
        let w5 = SidebarRowKey.workspace(WorkspaceID("w5"))
        run.list.hoveredKey = nil
        let before = try #require(frame(), "the Metal list rendered no frame")

        run.list.hoveredKey = w5
        let hovered = try #require(frame(), "no frame with the hover")
        print("METALLOOKS hoverDrew=\(hovered != before)")

        let templates = (metal.templates.made, metal.templates.kept, metal.templates.retaken)
        let replayed = metal.counters.looksReplayed
        run.list.hoveredKey = nil
        let after = try #require(frame(), "no frame after the hover left")
        #expect(metal.counters.looksReplayed > replayed, "the row the hover left did not replay its drawing")
        #expect((metal.templates.made, metal.templates.kept, metal.templates.retaken) == templates,
                "the row the hover left configured a template")
        #expect(after == before, "the replayed row does not draw as it did before the hover")
    }

    /// A group member drawn again (the hover came) replays its group line's slices, which did not change, and draws as a
    /// list with no kept drawing does. Regression: each slice laid the line view out and displayed it in full for every
    /// row that changed, 11% of the Metal rows' drawing in the n500 stream profile on cmux19.
    @Test func aMemberDrawnAgainReplaysItsGroupLine() throws {
        let run = Run(metal: true, height: 520)
        defer { run.close() }
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        func frame() -> Data? {
            metal.flush()
            return metal.view.surface.renderImage().flatMap { $0.dataProvider?.data as Data? }
        }
        let m1 = SidebarRowKey.workspace(WorkspaceID("m1"))
        run.list.hoveredKey = nil
        _ = try #require(frame(), "the Metal list rendered no frame")
        let replayed = metal.counters.linesReplayed
        run.list.hoveredKey = m1
        let hovered = try #require(frame(), "no frame with the hover on m1")
        #expect(metal.counters.linesReplayed > replayed, "m1 drew its group line again instead of replaying it")

        metal.looks.removeAll()
        metal.lineLooks.removeAll()
        metal.rowsChanged([m1])
        let fresh = try #require(frame(), "no frame with nothing kept")
        #expect(fresh == hovered, "m1 with its replayed line does not draw as it does with nothing kept")
    }
}
