import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A live row's template rests hidden while the row's own view draws it: its spinner does not keep turning unseen on the
/// shelf beside the view's (`ownViewKeepsLive`, `shownAgain`).
///
/// Regression (verifier-1, minor): a spinning row's template kept its spinner turning in the shelf for as long as the row
/// spun, and each change to the row laid it out again, though the row's own view drew the row.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalTemplateRestTests {
    @Test(.enabled(if: NSScreen.main != nil, "a spinner turns only on a screen: run on a GUI host")) func aSpinningRowsTemplateRestsWhileItsOwnViewSpins() async throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        // Status loops turn only with motion on (`Motion.indicators.animatesLoops`): this Mac's Reduce Motion is not the test's.
        Motion.reduceMotionOverride = false
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            Motion.reduceMotionOverride = nil
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        try #require(Motion.canAnimate(in: subject.list), "the list cannot animate here: no spinner turns, the test would say nothing")
        // A status loop turns only in a window WindowServer reports visible (`StatusIndicatorView.refresh`): in a covered
        // or locked session no spinner turns, in today's list either (`SidebarMetalSpinnerTests` fails there too).
        try #require(subject.hostView.window?.occlusionState.contains(.visible) == true,
                     "the bench window is not visible here (occluded or a locked session): no spinner turns, the test would say nothing")
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let list = subject.list
        list.setHovered(nil)
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        for _ in 0..<3 { await settle(metal, subject) }
        try #require(!metal.liveRows.contains(key), "\(id) is live while idle")

        subject.apply([.status(id: id, .working)])
        // The row turns live at its draw and gets its view at the next flush; the slot is left to the view once the
        // view owns it (`viewOwns`).
        var turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 40 && (turns < 3 || list.rowViews[key] == nil || metal.drawnByMetal.contains(key))
        let template = try #require(metal.templates.existing(key), "the row drew from no template")
        print("METALREST turns=\(turns) live=\(metal.liveRows.contains(key)) drawnHere=\(metal.drawnByMetal.contains(key)) "
              + "view=\(list.rowViews[key] != nil) turning=\(SidebarMetalLayerCompiler.turningLayer(in: template.layer ?? CALayer()) != nil)")
        let own = try #require(list.rowViews[key], "the spinning row has no view of its own")
        let turning = template.layer.flatMap { SidebarMetalList.liveUntil($0, now: CACurrentMediaTime()) }
        print("METALREST live=\(metal.liveRows.contains(key)) templateHidden=\(template.isHidden) templateTurning=\(String(describing: turning)) "
              + "own=\(own.layer?.isHidden == false)")
        #expect(metal.liveRows.contains(key), "the working row is not live")
        #expect(own.layer?.isHidden == false && !own.isHidden, "the spinning row's own view does not show")
        #expect(template.isHidden, "the row's template stays shown on the shelf while the row's own view draws it")
        #expect(turning == nil, "the row's template keeps an animation turning while the row's own view draws it")

        // A change to the spinning row lays no template out: its own view takes it.
        let configures = metal.counters.rowsDrawn
        subject.apply([.title(id: id, "Still working")])
        for _ in 0..<2 { await settle(metal, subject) }
        #expect(template.isHidden, "a change to the spinning row showed its template")
        #expect(metal.counters.rowsDrawn > configures, "the change to the spinning row was not drawn")

        subject.apply([.status(id: id, .idle)])
        turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 40 && metal.liveRows.contains(key)
        #expect(!metal.liveRows.contains(key), "the row stayed live after it stopped")
        #expect(metal.templates.existing(key)?.isHidden == false, "the row's template did not show again to draw the row")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// A live row whose own view does not own its slot (here hidden) draws here, its spinner on the GPU from its
    /// template: the template shows and turns (one owner per slot, `viewOwns`).
    @Test(.enabled(if: NSScreen.main != nil, "a spinner turns only on a screen: run on a GUI host")) func aSpinningRowDrawnHereKeepsItsTemplateTurning() async throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        // Status loops turn only with motion on (`Motion.indicators.animatesLoops`): this Mac's Reduce Motion is not the test's.
        Motion.reduceMotionOverride = false
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            Motion.reduceMotionOverride = nil
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        try #require(Motion.canAnimate(in: subject.list), "the list cannot animate here: no spinner turns, the test would say nothing")
        // A status loop turns only in a window WindowServer reports visible (`StatusIndicatorView.refresh`): in a covered
        // or locked session no spinner turns, in today's list either (`SidebarMetalSpinnerTests` fails there too).
        try #require(subject.hostView.window?.occlusionState.contains(.visible) == true,
                     "the bench window is not visible here (occluded or a locked session): no spinner turns, the test would say nothing")
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let list = subject.list
        list.setHovered(nil)
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .working)])
        var turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 40 && (turns < 3 || list.rowViews[key] == nil || metal.drawnByMetal.contains(key))
        let own = try #require(list.rowViews[key], "the spinning row has no view of its own")
        // The view stops owning the slot: the row draws here from its template, which shows again and turns.
        own.isHidden = true
        metal.rowsChanged([key])
        for _ in 0..<2 { await settle(metal, subject) }
        let template = try #require(metal.templates.existing(key), "the row drew from no template")
        #expect(metal.drawnByMetal.contains(key), "a live row whose view does not own its slot was left to that view")
        #expect(!template.isHidden, "the template of a row drawn here rests hidden")
        #expect(template.layer.flatMap { SidebarMetalLayerCompiler.turningLayer(in: $0) } != nil, "the template of a row drawn here does not turn its spinner")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// With Reduce Motion on (the app's own setting, in process: `Motion.reduceMotionOverride`), a working row's spinner
    /// stands still in today's list, and so it does with the Metal list on: no spinner turns on the row's view, its
    /// template or the GPU, and the row is not live.
    @Test(.enabled(if: NSScreen.main != nil, "a spinner turns only on a screen: run on a GUI host")) func withReduceMotionAWorkingRowStandsStillAsInTodaysList() async throws {
        let old = try await working(metal: false)
        let metal = try await working(metal: true)
        print("METALREDUCED old=\(old) metal=\(metal)")
        #expect(old.shows && !old.turns, "today's list turned a working row's spinner with Reduce Motion on, or drew no row")
        #expect(metal == old, "with the Metal list on the working row did \(metal), today's list \(old)")
    }

    private struct Still: Equatable, CustomStringConvertible {
        var shows = false
        var turns = false
        var live = false
        var description: String { "shows \(shows) turns \(turns) live \(live)" }
    }

    /// Sets a visible row working with Reduce Motion on and says what the row shows.
    private func working(metal on: Bool) async throws -> Still {
        Motion.reduceMotionOverride = true
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            Motion.reduceMotionOverride = nil
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, on)
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let list = subject.list
        list.setHovered(nil)
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .working)])
        func turning(_ layer: CALayer?) -> Bool { layer.flatMap { SidebarMetalLayerCompiler.turningLayer(in: $0) } != nil }
        var seen = Still()
        if let metal = list.metal {
            for _ in 0..<6 { await settle(metal, subject) }
            let own = list.rowViews[key]
            let ownShows = own.map { $0.layer?.isHidden == false && !$0.isHidden } ?? false
            let frame = metal.view.engine.lastFrame
            seen.shows = ownShows || frame.rows.contains { $0.id == SidebarMetalRow.id(key) }
            seen.turns = frame.hasSpinner || (ownShows && turning(own?.layer))
                || turning(metal.templates.existing(key)?.layer)
            seen.live = metal.liveRows.contains(key)
        } else {
            for _ in 0..<6 {
                SidebarMetalPinTests.show(subject)
                Self.spin(0.03)
                try? await Task.sleep(for: .milliseconds(20))
            }
            let view = list.rowViews[key]
            seen.shows = view.map { $0.layer?.isHidden == false && !$0.isHidden } ?? false
            seen.turns = seen.shows && turning(view?.layer)
        }
        return seen
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// One turn of the app, the main queue drained, and the Metal list flushed and drawn.
    private func settle(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject) async {
        SidebarMetalPinTests.show(subject)
        Self.spin(0.03)
        try? await Task.sleep(for: .milliseconds(20))
        metal.flush()
        metal.view.engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        metal.flush()
    }
}
