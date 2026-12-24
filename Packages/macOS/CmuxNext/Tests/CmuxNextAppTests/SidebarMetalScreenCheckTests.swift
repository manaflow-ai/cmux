import AppKit
import CmuxMetalListCore
import CmuxNextWakeups
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// The bench's blank frames come from what the screen shows, the frame made for it and the row views shown over it,
/// not from the frame the main thread built.
///
/// Regression: in the r19 over-list fling a slot under the pointer showed nothing and the row "unread menu" showed
/// twice (media/overlist-hover-n5000-light-r19.png), while the bench counted no blank frame: it read only the built
/// frame's `blankRows`.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalScreenCheckTests {
    @Test func aSlotNothingFillsIsBlankAndARowDrawnTwiceIsDoubled() throws {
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
        let bench = try #require(SidebarMetalListBenchSubject.wrapping(subject))
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        settle(metal, subject)
        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().first { !$0.pinned }?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        // The selected row keeps its view, hidden while the Metal list draws it.
        subject.model.click(WorkspaceID(id))
        list.reload(animated: false)
        settle(metal, subject)
        let layer = try #require(metal.view.layer as? CAMetalLayer)
        // Makes a frame now. A frame waits while every drawable is in use (`ListDrawableGate`, 0.1 s at most): it is
        // asked again, without running the run loop, whose flush would redo the list's own live rows.
        func draw() {
            let surface = metal.view.surface, before = surface.frameSerial
            metal.view.setNeedsRedraw()
            let deadline = Date(timeIntervalSinceNow: 1)
            while surface.frameSerial == before, Date() < deadline {
                surface.drawIfNeeded(layer: layer, now: max(metal.view.engine.now, CACurrentMediaTime()))
                if surface.frameSerial == before { Thread.sleep(forTimeInterval: 0.02) }
            }
            #expect(surface.frameSerial > before, "no frame was made")
        }
        // One turn of the app: the display link's frame, then the run loop observer before Core Animation's commit (the
        // flush, then `drawAhead`, which hides the views of the rows the Metal list draws whether or not a flush ran).
        func turn() {
            draw()
            metal.flush()
            metal.drawAhead()
        }
        // The frame just made, whenever the GPU presents it (the bench reads the newest presented).
        func check() -> ListBenchScreen { bench.screenCheck(of: metal.view.surface.frameSerial) }
        turn()
        // What the list leaves after its own turn: no row drawn twice. Regression: on cbec6882 the selected row's view
        // showed over the row the Metal list drew (doubled 1, not live, needsFlush false), which the flush, returning
        // early with nothing due, never undid; every turn now hides those views before the commit (`drawAhead`).
        let settled = check()
        print("SCREENCHECK settled=\(settled) live=\(metal.liveRows) selectedViewHidden=\(list.rowViews[key]?.layer?.isHidden == true) needsFlush=\(metal.needsFlush)")
        #expect(settled.doubled == 0 && settled.blank == 0, "the list's own turn left a row drawn twice or blank: \(settled)")
        // The detector against a known state: every view hidden but the live rows' (`hideRowViews`).
        metal.hideRowViews(list)
        let still = check()
        #expect(still == ListBenchScreen(), "views hidden as the flush hides them: \(still), live \(metal.liveRows)")

        let view = try #require(list.rowViews[key]?.layer, "the selected row has no view")
        #expect(view.isHidden, "the Metal list draws the selected row with its view hidden")
        view.isHidden = false
        let twice = check()
        #expect(twice.doubled == 1, "the row's view shows over the Metal row: \(twice)")
        view.isHidden = true

        // The Metal list leaves the row to its view (live), and the view is hidden: the slot shows nothing.
        metal.liveRows.insert(key)
        draw()
        let empty = check()
        #expect(empty.blank == 1, "a slot neither fills: \(empty)")
        metal.liveRows.remove(key)
        draw()
        metal.hideRowViews(list)
        #expect(check() == ListBenchScreen())

        // The clip moved and no frame was made for it yet: the frame on screen lags the views.
        subject.scrollOffset = 40
        #expect(check().lagging, "the frame on screen at the old offset does not lag")
        draw()
        #expect(!check().lagging)
    }

    /// A scroll a display link's callback made (a fling's tick) draws its frame before that callback returns: macOS's
    /// update cycle flushes the transaction right after the display links' callbacks (AppKit `stepTransactionFlush`),
    /// before the run loop's before-waiting observers, so a frame left for the turn's end goes out a commit after the
    /// views the scroll moved. Regression: r21 drew only at the turn's end, and its n5000 over-list fling on cmux19
    /// showed rows off the grid or empty slots in 512 of 583 recorded frames (old 0 of 584).
    @Test func aScrollInADisplayLinksCallbackDrawsItsFrameBeforeTheCycleFlushes() throws {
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
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        settle(metal, subject)
        #expect(SidebarMetalList.commitDraw & 2 != 0, "the frame scheduler's frame draws the Metal list's due frame")
        let surface = metal.view.surface
        let clip = try #require(subject.list.enclosingScrollView?.contentView)
        let scheduler = FrameScheduler.forView(subject.list)
        // Past the drawable gate's patience: no present comes back in a test, and a full gate would defer the frame.
        Thread.sleep(forTimeInterval: 0.15)
        let before = surface.frameSerial, inCycle = metal.counters.framesInCycle
        subject.scrollOffset = 240
        #expect(surface.frameSerial == before, "nothing draws in the scroll itself")
        scheduler.frameDidFire()
        let offset = SidebarMetalList.shownOffset(clip.bounds.minY, scale: clip.window?.backingScaleFactor ?? 2)
        print("INCYCLE serial \(before)->\(surface.frameSerial) offset \(metal.view.engine.lastFrame.offset) clip \(offset) inCycle \(metal.counters.framesInCycle - inCycle) deferred \(surface.framesDeferred)")
        #expect(surface.frameSerial > before, "the frame the scroll made due did not draw in the display link's callback")
        #expect(abs(metal.view.engine.lastFrame.offset - offset) < 0.01, "the frame drawn is not at the clip's offset")
        #expect(metal.counters.framesInCycle > inCycle)
    }

    /// A scroll that no frame loop makes (a trackpad's scroll event) draws its frame in AppKit's display pass, after the
    /// cycle's layout has placed the list's views and before the cycle flushes them.
    ///
    /// Regression: the display pass never reached the Metal view's `updateLayer` (its layer does not forward `display`):
    /// r22 on cmux19, display pass only, 0 of 2,060 ticks drew in the cycle and 482 of 585 recorded frames showed rows
    /// and views apart; r22d, with the view's redraw policy asking for the pass, still 0 of 1,913.
    @Test func aScrollDrawsItsFrameInTheDisplayPass() throws {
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
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        settle(metal, subject)
        // AppKit runs no display pass for a window that is not on screen (a headless test host).
        guard SidebarMetalLiveFoldTests.windowShows(subject, "DISPLAYPASS", why: "AppKit runs no display pass") else { return }
        #expect(SidebarMetalList.commitDraw & 1 != 0, "the display pass draws the Metal list's due frame")
        let surface = metal.view.surface
        let clip = try #require(subject.list.enclosingScrollView?.contentView)
        Thread.sleep(forTimeInterval: 0.15)
        let before = surface.frameSerial, inCycle = metal.counters.framesInCycle
        subject.scrollOffset = 240
        #expect(metal.view.displayPassPending, "the scroll did not mark the display pass")
        subject.hostView.window?.displayIfNeeded()
        let offset = SidebarMetalList.shownOffset(clip.bounds.minY, scale: clip.window?.backingScaleFactor ?? 2)
        print("DISPLAYPASS serial \(before)->\(surface.frameSerial) offset \(metal.view.engine.lastFrame.offset) clip \(offset) inCycle \(metal.counters.framesInCycle - inCycle)")
        #expect(surface.frameSerial > before, "the frame the scroll made due did not draw in the display pass")
        #expect(abs(metal.view.engine.lastFrame.offset - offset) < 0.01, "the frame drawn is not at the clip's offset")
        #expect(metal.counters.framesInCycle > inCycle)
    }

    private func settle(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject) {
        SidebarMetalPinTests.show(subject)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        metal.flush()
        metal.view.engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        metal.flush()
    }
}
