import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A spinning row whose group folds and opens again shows again, spinning, as on today's list: the Metal list draws no
/// live row, so its own view must come back whole (in the list, shown, at its slot, opaque, unmasked) with its spinner
/// turning.
///
/// Regression: on cmux23 (r20, n50 collapse, dark) the open group's spinning rows came back as empty slots, title and
/// all, and stayed empty; in light they showed a still ring. Today's list folded the same rows and turned them.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalLiveFoldTests {
    @Test(arguments: ["dark", "light"])
    func aSpinningRowWhoseGroupFoldsAndOpensShowsAgain(_ appearance: String) throws {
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
        _ = ListBenchAppearance.settle(appearance, view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        guard Motion.canAnimate(in: subject.list) else {
            print("LIVEFOLD skipped: the list cannot animate here (screen \(subject.hostView.window?.screen != nil))")
            if SidebarMetalFoldCurveTests.displayRequired { Issue.record("the display step's list cannot animate") }
            return
        }
        guard Self.windowShows(subject, "LIVEFOLD") else { return }
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        subject.scrollOffset = 0
        pump(metal, subject, seconds: 0.5)

        // The last grouped workspace on screen: its group folds and opens as the bench's collapse phase folds them.
        let list = subject.list
        let shown = subject.visibleWorkspaces().map { SidebarRowKey.workspace(WorkspaceID($0.id)) }
        var grouped: (key: SidebarRowKey, group: GroupID)?
        for key in shown.reversed() {
            if let group = list.displayed.row(for: key)?.group {
                grouped = (key, group)
                break
            }
        }
        let (key, group) = try #require(grouped, "no grouped workspace on screen")
        guard case let .workspace(id) = key else { return }
        subject.apply([.status(id: id.rawValue, .working)])
        pump(metal, subject, seconds: 0.5)
        let before = look(key, metal, list)
        print("LIVEFOLD \(appearance) before \(before) loops=\(Motion.indicators.animatesLoops)")
        try #require(before.isWhole, "the spinning row did not show before the fold: \(before)")

        subject.setGroup(group.rawValue, collapsed: true)
        pump(metal, subject, seconds: 0.8)
        #expect(list.displayed.row(for: key) == nil, "the group did not fold")
        subject.setGroup(group.rawValue, collapsed: false)
        pump(metal, subject, seconds: 0.8)

        let after = look(key, metal, list)
        print("LIVEFOLD \(appearance) after \(after)")
        #expect(after.live, "the row no longer counts as spinning after its group opened")
        #expect(after.hasView, "the spinning row has no view after its group opened")
        #expect(after.inList, "the spinning row's view is not in the list")
        #expect(after.shown, "the spinning row's view is hidden: \(after)")
        #expect(after.atSlot, "the spinning row's view is not at its slot: \(after)")
        #expect(after.opaque, "the spinning row's view is not opaque: \(after)")
        #expect(after.unmasked, "the spinning row's view is still clipped by the fold: \(after)")
        #expect(after.turns, "the spinning row's spinner does not turn: \(after)")
    }

    /// The rows a fixture loads working, and a row that starts working after, keep turning across a change of look: each
    /// is live, its own view shows it whole and turning. On cmux23 (r20) the light pass after the dark one drew them as
    /// still rings.
    @Test func spinningRowsKeepTurningAcrossALoadAndALookChange() throws {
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
        _ = ListBenchAppearance.settle("dark", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        guard Motion.canAnimate(in: subject.list) else {
            print("LIVELOOK skipped: the list cannot animate here")
            if SidebarMetalFoldCurveTests.displayRequired { Issue.record("the display step's list cannot animate") }
            return
        }
        guard Self.windowShows(subject, "LIVELOOK") else { return }
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        let fixture = try #require(ListFixture.named("n50"), "no n50 fixture")
        let working = Set(fixture.workspaces.filter { $0.status == .working }.map(\.id))
        let list = subject.list
        func check(_ stage: String) {
            subject.scrollOffset = 0
            pump(metal, subject, seconds: 0.5)
            let keys = subject.visibleWorkspaces().map(\.id).filter(working.contains).map { SidebarRowKey.workspace(WorkspaceID($0)) }
            print("LIVELOOK \(stage) working on screen: \(keys.count)")
            #expect(!keys.isEmpty, "\(stage): no working row on screen")
            for key in keys {
                let seen = look(key, metal, list)
                print("LIVELOOK \(stage) \(key) \(seen)")
                #expect(seen.isWhole, "\(stage): \(key) does not show whole and turning: \(seen)")
            }
        }
        subject.load(fixture)
        check("dark load")
        subject.load(fixture)
        check("dark reload")
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        check("light look")
        subject.load(fixture)
        check("light load")
    }

    struct Look: CustomStringConvertible {
        var live = false, hasView = false, inList = false, shown = false, atSlot = false, opaque = false
        var unmasked = false, turns = false
        var detail = ""
        var isWhole: Bool { live && hasView && inList && shown && atSlot && opaque && unmasked && turns }
        var description: String {
            "live=\(live) view=\(hasView) inList=\(inList) shown=\(shown) atSlot=\(atSlot) opaque=\(opaque) "
                + "unmasked=\(unmasked) turns=\(turns) \(detail)"
        }
    }

    private func look(_ key: SidebarRowKey, _ metal: SidebarMetalList, _ list: SidebarListView) -> Look {
        var look = Look()
        look.live = metal.liveRows.contains(key)
        guard let view = list.rowViews[key], let layer = view.layer, let row = list.displayed.row(for: key) else { return look }
        look.hasView = true
        look.inList = view.superview === list
        look.shown = !view.isHiddenOrHasHiddenAncestor && !layer.isHidden
        let target = list.frame(for: row)
        look.atSlot = view.frame == target
        let presented = layer.presentation()?.opacity ?? layer.opacity
        look.opaque = view.alphaValue > 0.99 && presented > 0.99
        look.unmasked = layer.mask == nil
        let indicators = Self.indicators(in: view)
        look.turns = indicators.contains { !$0.isHiddenOrHasHiddenAncestor && $0.indicator.runningAnimation != nil }
        look.detail = "frame=\(view.frame) target=\(target) alpha=\(view.alphaValue) presented=\(presented) "
            + "anims=\(layer.animationKeys() ?? []) clips=\(view.clipsToBounds) indicators=\(indicators.count) "
            + "running=\(indicators.map { "\(String(describing: $0.indicator.runningAnimation))" })"
        return look
    }

    /// Whether the bench window shows by its occlusion state. A status indicator starts its spinner only on a window
    /// that does, in today's list as in the Metal one; the fleet's display workers report the bench window not visible
    /// (occlusion without `.visible`, `isVisible` true), so no spinner turns there and these tests would read a still
    /// spinner as a lost row. They say so instead, and fail on a display step, which should show the window.
    static func windowShows(_ subject: SidebarListBenchSubject, _ tag: String, why: String = "no spinner turns") -> Bool {
        guard let window = subject.hostView.window, !window.occlusionState.contains(.visible) else { return true }
        print("\(tag) skipped: the bench window is not visible here (occlusion \(window.occlusionState.rawValue), isVisible \(window.isVisible))")
        if SidebarMetalFoldCurveTests.displayRequired { Issue.record("the bench window is not visible here: \(why)") }
        return false
    }

    static func indicators(in view: NSView) -> [StatusIndicatorView] {
        var found: [StatusIndicatorView] = []
        var pending = [view]
        while let next = pending.popLast() {
            if let indicator = next as? StatusIndicatorView { found.append(indicator) } else { pending += next.subviews }
        }
        return found
    }

    /// Runs the run loop and the Metal list's frames for `seconds` of real time, so the fold's springs run and end.
    private func pump(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject, seconds: Double) {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat {
            SidebarMetalPinTests.show(subject)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.0 / 60))
            metal.flush()
            metal.view.engine.advance(to: CACurrentMediaTime())
            _ = metal.view.surface.renderImage()
        } while Date() < end
        metal.flush()
    }
}
