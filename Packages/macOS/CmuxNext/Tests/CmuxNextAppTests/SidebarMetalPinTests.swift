import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import Testing

/// A pin moves one row: the Metal list lays out that row, the rows a move brings on screen and the headers (which roll
/// up their members), not every row on screen. Each row keeps its drawing while it only moves, and while the group line
/// beside it only grows or shrinks somewhere off its slot (`SidebarMetalLineSlice.drawn`).
///
/// Regression: each line slice held the group line's whole frame, so a pin out of a group (or an insert into one)
/// changed every member's slice and laid out every member on screen again: 699 rows over 23 applies in the bench's
/// n5000 pin on cmux19, main thread 42 ms per frame at p95.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalPinTests {
    @Test func aPinAt5000RowsLaysOutOnlyTheRowsItMoves() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            NSApp.appearance = nil
        }
        ListBenchAppearance.begin("light")
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n5000"), "no n5000 fixture"))
        Self.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        subject.scrollOffset = (subject.contentHeight - subject.viewportHeight) / 2
        settle(metal, subject)

        let shown = metal.view.engine.lastFrame.rows
        let headers = shown.filter { !$0.id.hasPrefix("w:") }.count
        let ids = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(5).map(\.id)
        try #require(shown.count >= 12 && ids.count == 5, "the n5000 pose shows \(shown.count) rows, \(ids.count) to pin")

        let before = metal.view.engine.counters.rowsLaidOut
        for (id, pinned) in ids.map({ ($0, true) }) + ids.map({ ($0, false) }) {
            subject.setPinned(id, pinned: pinned)
            settle(metal, subject)
        }
        let relaid = metal.view.engine.counters.rowsLaidOut - before
        let changes = ids.count * 2
        print("METALPIN shown=\(shown.count) headers=\(headers) changes=\(changes) relaid=\(relaid) "
              + "estimated=\(metal.view.engine.counters.heightsEstimated) blank=\(metal.view.engine.lastFrame.blankRows)")
        #expect(relaid <= changes * (headers + 4),
                "\(changes) pins laid out \(relaid) rows (\(shown.count) on screen, \(headers) of them headers)")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing after the pins")
    }

    /// A streamed title or status (`patchRowsNow`) lays out the rows it changed and makes no snapshot. Regression: each
    /// patch set the list's layout, which made a snapshot of the held rows, and then an O(rows) diff of the whole layout
    /// (n5000 stream CPU p95 old 4.0 ms, Metal 10.2 on cmux19).
    @Test func aStreamedChangeMakesNoSnapshot() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n5000"), "no n5000 fixture"))
        Self.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        subject.scrollOffset = (subject.contentHeight - subject.viewportHeight) / 2
        settle(metal, subject)

        let engine = metal.view.engine
        let ids = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(3).map(\.id)
        try #require(ids.count == 3, "the n5000 pose shows \(ids.count) workspaces to change")
        func display(_ id: String) -> ListRowDisplay? { engine.lastFrame.rows.first { $0.id == "w:" + id }?.display }
        let before = ids.map(display)
        let snapshots = engine.counters.snapshotsApplied, patches = metal.counters.contentPatches
        let laid = engine.counters.rowsLaidOut
        subject.apply([.title(id: ids[0], "streamed title"), .status(id: ids[1], .failed), .unread(id: ids[2], 4)])
        settle(metal, subject)
        let relaid = engine.counters.rowsLaidOut - laid
        print("METALSTREAM snapshots=\(engine.counters.snapshotsApplied - snapshots) patches=\(metal.counters.contentPatches - patches) relaid=\(relaid)")
        #expect(engine.counters.snapshotsApplied == snapshots, "a streamed change that moves no row made a snapshot")
        #expect(metal.counters.contentPatches > patches, "the streamed change did not come as a patch")
        for (index, id) in ids.enumerated() {
            #expect(display(id) !== before[index], "\(id) kept the drawing it had before its change")
        }
        #expect(relaid <= 12, "3 streamed rows laid out \(relaid) rows")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing after the stream")
    }

    /// With the spares stocked, a streamed change brings no look for more on the idle turns after it; a scroll does.
    /// Regression: every change marked the stock for another look, and each look counted free views per row past the
    /// reach (n5000 stream CPU p95 old 3.9 ms, Metal 10.7; n500 old 4.7, Metal 10.9, cmux19).
    @Test func aStreamedChangeLooksForNoSpares() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n500"), "no n500 fixture"))
        Self.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        subject.scrollOffset = (subject.contentHeight - subject.viewportHeight) / 2
        settle(metal, subject)
        var turns = 0
        // Until the stock is found full for this place: one found full at the top before the scroll says nothing here,
        // and the first idle turn after the change would then stock for the scroll, not for the change (diagnosed on
        // 66c1ef3f: stockedFor at clip minY -0.5 with the clip at 7008.5).
        func stockState() -> [Double] {
            let clip = subject.list.enclosingScrollView?.contentView.bounds ?? .zero
            let t = metal.templates
            return [Double(clip.minY), Double(clip.width), Double(clip.height), Double(subject.list.displayed.rows.count),
                    Double(subject.list.displayed.totalHeight), Double(t.made + t.retaken + t.sparesTaken)]
        }
        while turns < 40, metal.templates.stockedFor != stockState() {
            idle(metal)
            metal.stockSparesWhenIdle()
            turns += 1
        }
        try #require(metal.templates.stockedFor == stockState(),
                     "the stock was not found full after \(turns) idle turns (\(Self.busy(metal)), spares \(metal.templates.spareCount))")

        print("METALSPAREDIAG state=\(stockState()) stockedFor=\(String(describing: metal.templates.stockedFor))")
        let looks = metal.templates.stockLooks, made = metal.templates.sparesMade
        let ids = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(2).map(\.id)
        try #require(ids.count == 2, "the n500 pose shows \(ids.count) workspaces to change")
        subject.apply([.title(id: ids[0], "streamed title"), .status(id: ids[1], .failed)])
        settle(metal, subject)
        idle(metal)
        metal.stockSparesWhenIdle()
        print("METALSPARELOOKS stocked=\(turns) looks=\(metal.templates.stockLooks - looks) made=\(metal.templates.sparesMade - made)")
        #expect(metal.templates.stockLooks == looks, "a streamed change brought a look for spares")
        #expect(metal.templates.sparesMade == made, "a streamed change made spares")

        subject.scrollOffset += SidebarMetalList.spareBand
        settle(metal, subject)
        idle(metal)
        metal.stockSparesWhenIdle()
        #expect(metal.templates.stockLooks > looks, "a scroll brought no look for spares")
    }

    /// A streamed change draws its rows before the turn's commit (`drawAhead`), and the frame after only places them.
    /// Regression: the rows drew inside the display link's tick, a turn of its own, so AppKit committed and laid out the
    /// window twice each frame (n500 stream on cmux19: CPU p95 old 5.2 ms, Metal 11.7; frame p95 8.3 ms, Metal 16.7).
    @Test func aStreamedChangeDrawsBeforeTheTurnCommits() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n500"), "no n500 fixture"))
        Self.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        settle(metal, subject)

        let engine = metal.view.engine
        let ids = subject.visibleWorkspaces().filter { !$0.pinned }.prefix(3).map(\.id)
        try #require(ids.count == 3, "the n500 pose shows \(ids.count) workspaces to change")
        // The display link idles (it pauses after a few still frames; only the flush starts it again), so no tick can
        // draw the change before the turn's own flush does.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let ahead = metal.counters.rowsDrawnAhead
        subject.apply([.title(id: ids[0], "streamed title"), .status(id: ids[1], .failed), .unread(id: ids[2], 4)])
        Self.show(subject)
        // The turn ends: the flush observer flushes and draws ahead, before any tick.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let drawnAhead = metal.counters.rowsDrawnAhead - ahead
        _ = metal.view.surface.renderImage()
        print("METALAHEAD drawnAhead=\(drawnAhead) frameLayouts=\(engine.lastFrame.syncLayouts)")
        #expect(drawnAhead >= ids.count, "the turn drew \(drawnAhead) of the \(ids.count) changed rows before it committed")
        #expect(engine.lastFrame.syncLayouts == 0, "the frame laid out \(engine.lastFrame.syncLayouts) rows itself")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing after the stream")
    }

    /// A streamed change to a row past the rows the list would realize (`SidebarStyle.overscan`) lays nothing out: it
    /// lays out when it scrolls near, as a row view is made then. Regression: the Metal rows laid out half a viewport
    /// past each edge of the clip, 1.45 times the rows a streamed change touched (n500 stream on cmux19, CPU p95 old
    /// 3.6 ms, Metal 7.2).
    @Test func aChangePastTheListsOverscanLaysOutNothing() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n500"), "no n500 fixture"))
        Self.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        settle(metal, subject)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        let engine = metal.view.engine
        let clip = try #require(subject.list.enclosingScrollView?.contentView, "the list has no clip")
        let edge = clip.bounds.maxY + SidebarStyle.overscan, formerEdge = clip.bounds.maxY + clip.bounds.height / 2
        let far = subject.list.displayed.rows.first { row in
            guard case .workspace = row.key else { return false }
            let y = subject.list.frame(for: row).minY
            return y > edge + 4 && y < formerEdge - 4
        }
        guard case let .workspace(id)? = far?.key else {
            Issue.record("no workspace row between \(edge) and \(formerEdge)")
            return
        }
        #expect(abs(engine.overscan * Double(clip.bounds.height) - Double(SidebarStyle.overscan)) < 0.5,
                "the Metal rows lay out \(engine.overscan * Double(clip.bounds.height)) pt past the clip, the list \(SidebarStyle.overscan)")
        let laid = engine.counters.rowsLaidOut
        let key = SidebarRowKey.workspace(id)
        try #require(metal.drawnInputs[key] == nil, "the row \(Int(edge)) pt and more below the clip was drawn before the change")
        subject.apply([.title(id: id.rawValue, "streamed title past the edge")])
        Self.show(subject)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        _ = metal.view.surface.renderImage()
        // The row itself: a row on screen may lay out again in the turn for its own reasons (CI: one did, 29 against 28).
        print("METALPASTEDGE laid=\(engine.counters.rowsLaidOut - laid)")
        #expect(metal.drawnInputs[key] == nil, "a change \(Int(edge)) pt and more below the clip laid its row out")
        #expect(engine.counters.rowsLaidOut - laid <= 1, "a change past the clip laid out \(engine.counters.rowsLaidOut - laid) rows")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// One run loop turn for the list's apply, then the Metal list's flush and a frame.
    /// Shows the bench's model now, in this turn, as the bench's poses do (`SidebarView.renderNow`): a change nobody in
    /// the window asked for waits while the pointer is over the rows, and a test host's pointer may be.
    static func show(_ subject: SidebarListBenchSubject) {
        subject.sidebar.renderNow()
        subject.list.layoutSubtreeIfNeeded()
    }

    /// Draws frames until the engine has nothing to draw and nothing moving: the idle turn spares are stocked on. A test
    /// host's display link may not tick (on CI the engine's motion never ended), so its clock and frames move here.
    private func idle(_ metal: SidebarMetalList) {
        var frames = 0
        while frames < 80, !Self.busy(metal).isEmpty {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            metal.view.engine.advance(to: CACurrentMediaTime())
            _ = metal.view.surface.renderImage()
            frames += 1
        }
    }

    static func busy(_ metal: SidebarMetalList) -> String {
        [metal.view.engine.needsDisplay ? "needsDisplay" : nil, metal.view.engine.hasMotion ? "motion" : nil,
         metal.view.surface.inMotion ? "inMotion" : nil].compactMap { $0 }.joined(separator: ",")
    }

    private func settle(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject) {
        Self.show(subject)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        metal.flush()
        _ = metal.view.surface.renderImage()
    }
}
