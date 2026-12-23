import AppKit
import CmuxMetalListCore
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

        // The bench's own read: the frame presented with the commit is on screen before its present callback comes
        // back, which on a display that reports no present time is after the next tick. Regression: r21 (66c1ef3f)
        // read the newest called-back frame, the one before the commit's, and counted lag on 2185 of 2227 ticks of the
        // n5000 over-list fling on cmux19. The frame drawn here cannot have been presented yet: an in-transaction
        // present goes out when the transaction commits, and the run loop does not run.
        let surface = metal.view.surface
        #expect(bench.presentsWithCommit, "the sidebar presents its frames in the transaction")
        #expect(surface.transactionSerial == surface.frameSerial, "the frame drawn went out with the transaction")
        surface.presents.presented(serial: surface.frameSerial, presentedTime: 0, now: CACurrentMediaTime())
        subject.scrollOffset = 80
        draw()
        metal.hideRowViews(list)
        #expect(surface.presents.newestPresented == surface.frameSerial - 1, "the frame before called back, not this one")
        let onScreen = bench.screenCheck()
        print("SCREENCHECK committed=\(onScreen) transaction=\(surface.transactionSerial) presented=\(surface.presents.newestPresented)")
        #expect(!onScreen.lagging && !onScreen.viewLagging, "the frame sent with the commit reads as lagging: \(onScreen)")
        #expect(onScreen.doubled == 0, "\(onScreen)")
        // r21's meter, on the same state, reads the frame before the commit's (the `v1*` counters keep it).
        #expect(bench.calledBackScreenCheck().lagging, "r21's meter reads the called-back frame, at the old offset")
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
