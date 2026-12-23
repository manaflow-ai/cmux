import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A row whose status turns a spinner is drawn by its own view: Core Animation turns the spinner in the render server,
/// as for today's rows, and the Metal list draws no spinner, so no frame loop runs for one. When it stops, its view hides
/// and the Metal list draws the row again.
///
/// Regression: the Metal list drew the spinner, so a spinner on screen drew a Metal frame every display tick (n5000
/// stream on cmux19: 1,258 Metal frames of 1,258 ticks, main thread p50 old 0.29 ms, Metal 0.86).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalSpinnerTests {
    @Test func aSpinningRowIsDrawnByItsOwnView() throws {
        // Spinners turn only where Reduce Motion is off (`Motion.indicators.animatesLoops`); a display host with it on
        // turns none, and the test would read a missing spinner as a lost row. Pin it off, in process, for this test.
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        guard Motion.canAnimate(in: subject.list) else {
            // The row views animate only where `Motion.canAnimate` says so: a window with a screen that is awake and in
            // sight. A fleet test host can have a screen and still not animate (its display asleep, the window out of
            // sight): no spinner turns to hand to its view. The bench on a GUI Mac counts the hand-offs
            // (`metal.spinnerRows`, `metal.spinnerChanges`).
            print("METALSPINNER skipped: the list cannot animate here (screen \(subject.hostView.window?.screen != nil))")
            if SidebarMetalFoldCurveTests.displayRequired { Issue.record("the display step's list cannot animate") }
            return
        }
        guard SidebarMetalLiveFoldTests.windowShows(subject, "METALSPINNER") else { return }
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n500"), "no n500 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        subject.scrollOffset = (subject.contentHeight - subject.viewportHeight) / 2
        settle(metal, subject)

        let engine = metal.view.engine
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        func items() -> [ListDrawItem]? { engine.lastFrame.rows.first { $0.id == "w:" + id }?.display.items }
        func viewShows() -> Bool { subject.list.rowViews[key].map { $0.layer?.isHidden == false && !$0.isHidden } ?? false }

        subject.apply([.status(id: id, .idle)])
        settle(metal, subject)
        try #require(!metal.liveRows.contains(key), "\(id) spins while idle")
        let drawnIdle = items()?.count ?? 0

        subject.apply([.status(id: id, .working)])
        settle(metal, subject)
        settle(metal, subject)
        let spinItems = items()
        print("METALSPINNER spinning=\(metal.liveRows.count) rows=\(metal.counters.spinnerRows) changes=\(metal.counters.spinnerChanges) "
              + "loops=\(Motion.indicators.animatesLoops) items=\(spinItems?.map { "\($0.kind)" } ?? []) hasSpinner=\(engine.lastFrame.hasSpinner) idleItems=\(drawnIdle) view=\(viewShows())")
        #expect(metal.liveRows.contains(key), "a working row's template turned no spinner")
        #expect(spinItems != nil, "the spinning row has no display in the frame")
        #expect(spinItems?.contains { $0.kind == .spinner } == false, "the Metal list drew the row's spinner")
        #expect(!engine.lastFrame.hasSpinner, "a spinner on screen keeps the Metal frame loop running")
        #expect(viewShows(), "the spinning row's own view does not show")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing while one spins")

        subject.apply([.status(id: id, .idle)])
        settle(metal, subject)
        settle(metal, subject)
        #expect(!metal.liveRows.contains(key), "the row still counts as spinning after it stopped")
        #expect(!viewShows(), "the row's view still shows after it stopped spinning, over the row the Metal list draws")
        #expect((items()?.count ?? 0) > 0, "the Metal list did not draw the row again after it stopped spinning")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing after the spinner stopped")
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
