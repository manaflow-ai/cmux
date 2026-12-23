import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A row that moves on its own, or whose controls a person works, is drawn by its own view while it does
/// (`SidebarMetalList+LiveRows`).
///
/// Regressions: the Metal list compiled a row's model layers, so a pulse, a breath, the native spinner (a keyframe
/// rotation), a marquee title and a hover fill fading drew still; and the close and more buttons' hover and pressed fills
/// never showed, since the pointer works the row's own view, whose layer the Metal list hid.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalLiveRowsTests {
    @Test func everyKindOfRowAnimationCountsAsLiveUntilItEnds() {
        let now = CACurrentMediaTime()
        let root = CALayer(), child = CALayer()
        root.addSublayer(child)
        #expect(SidebarMetalList.liveUntil(root, now: now) == nil, "a still layer counts as live")

        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        child.add(pulse, forKey: "pulse")
        #expect(SidebarMetalList.liveUntil(root, now: now) == .infinity, "a repeating pulse is not live for good")
        child.removeAllAnimations()

        let step = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        step.values = [0, Double.pi, 2 * Double.pi]
        step.duration = 1
        step.repeatCount = .infinity
        child.add(step, forKey: "step")
        #expect(SidebarMetalList.liveUntil(root, now: now) == .infinity, "the native spinner's keyframe rotation is not live")
        child.removeAllAnimations()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.duration = 0.3
        // Begun now, as a committed animation is: an uncommitted one (begin time 0) starts whenever it is asked.
        fade.beginTime = child.convertTime(now, from: nil)
        child.add(fade, forKey: "fade")
        let end = SidebarMetalList.liveUntil(root, now: now)
        print("METALLIVE fadeEnd=\((end ?? 0) - now)")
        #expect(end.map { abs($0 - now - 0.3) < 0.05 } == true, "a 0.3 s fade ends at \(String(describing: end.map { $0 - now }))")
        #expect(SidebarMetalList.liveUntil(root, now: now + 1) == nil, "an ended fade still counts as live")

        let marquee = CAKeyframeAnimation(keyPath: "transform.translation.x")
        marquee.values = [0, -40, 0]
        marquee.duration = 4
        marquee.beginTime = root.convertTime(now, from: nil) + 0.5
        marquee.fillMode = .backwards
        child.removeAllAnimations()
        child.add(marquee, forKey: "transform.translation.x")
        let marqueeEnd = SidebarMetalList.liveUntil(root, now: now)
        #expect(marqueeEnd.map { abs($0 - now - 4.5) < 0.05 } == true,
                "a marquee that starts in 0.5 s ends at \(String(describing: marqueeEnd.map { $0 - now }))")
    }

    /// The list's row motion on a row view's own layer (its frame on the move spring, its fade) is not a row moving
    /// inside: the Metal list moves and fades the row itself. Anything under the row's layer still counts.
    @Test func theListsRowMotionOnARowsOwnLayerIsNotLive() {
        let now = CACurrentMediaTime()
        let root = CALayer(), child = CALayer()
        root.addSublayer(child)
        for path in ["position", "bounds.size", "opacity"] {
            let move = CABasicAnimation(keyPath: path)
            move.duration = 5
            root.add(move, forKey: "move.\(path)")
        }
        #expect(SidebarMetalList.liveUntil(root, now: now, skipsRowMotion: true) == nil, "the list's row motion made the row live")
        #expect(SidebarMetalList.liveUntil(root, now: now) != nil, "a template's own frame animation no longer counts")

        let glow = CABasicAnimation(keyPath: "backgroundColor")
        glow.duration = 5
        root.add(glow, forKey: "glow")
        #expect(SidebarMetalList.liveUntil(root, now: now, skipsRowMotion: true) != nil, "a fill animating on the row's layer is not live")
        root.removeAnimation(forKey: "glow")

        let slide = CABasicAnimation(keyPath: "position")
        slide.duration = 5
        child.add(slide, forKey: "slide")
        #expect(SidebarMetalList.liveUntil(root, now: now, skipsRowMotion: true) != nil, "a layer moving inside the row is not live")
    }

    /// A kept row (the selection) whose own view the list moves costs a flush or two, not one every turn of the move;
    /// one whose view moves inside turns live, so it too is looked at once.
    ///
    /// Regression: a kept row whose view moved was marked changed, drew from its kept look (which never says whether
    /// the row moves) and was looked at again the next turn, for as long as the view moved: n50 drag on cmux19, 2,930
    /// flushes in 352 frames (r15: 58), CPU p95 old 4.6, Metal 8.3 ms (r17).
    @Test func aKeptRowWhoseViewMovesIsLookedAtOnce() async throws {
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
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        // The selection: a kept row the Metal list draws (the hover is drawn by its own view, `drawsHoverWithItsView`).
        list.hoveredKey = nil
        subject.model.click(WorkspaceID(id))
        list.reload(animated: false)
        await settle(metal, subject)
        await settleUntilStill(metal, subject, key)
        try #require(list.selectedRowKey == key, "the row is not selected")
        let layer = try #require(list.rowViews[key]?.layer, "the selected row has no view of its own")
        try #require(!metal.liveRows.contains(key), "the idle selected row is live before anything moves")

        // The list moves the row (a drag, a fold): its frame and fade on the row's own layer.
        for path in ["position", "opacity"] {
            let move = CABasicAnimation(keyPath: path)
            move.duration = 5
            layer.add(move, forKey: "test.move.\(path)")
        }
        let before = metal.counters.flushes
        metal.rowsChanged([key])
        for _ in 0..<6 { await settle(metal, subject) }
        let moved = metal.counters.flushes - before
        print("METALLIVEMOVE flushes=\(moved) live=\(metal.liveRows.contains(key))")
        #expect(!metal.liveRows.contains(key), "the list moving the row made it live")
        #expect(moved <= 16, "\(moved) flushes in 6 turns while the list moved a kept row")
        layer.removeAllAnimations()

        // Something inside the row moves (a marquee): the row turns live, and is not looked at again.
        // On the title, where a marquee runs: the list's configure resets the row's other layers every turn, which took a
        // test animation on its first sublayer away before the recheck looked (diagnosed on 66c1ef3f).
        let inner = try #require((list.rowViews[key] as? WorkspaceRowView)?.title.layer, "the row's title has no layer")
        let slide = CABasicAnimation(keyPath: "position")
        slide.duration = 5
        inner.add(slide, forKey: "test.slide")
        let start = metal.counters.flushes
        func slideState(_ stage: String) {
            let own = list.rowViews[key]
            print("METALLIVESLIDEDIAG \(stage) sameView=\(own?.layer === layer) innerKeys=\(inner.animationKeys() ?? []) "
                  + "ownUntil=\(String(describing: own?.layer.flatMap { SidebarMetalList.liveUntil($0, now: CACurrentMediaTime(), skipsRowMotion: true) })) "
                  + "kept=\(metal.keptKeys(list).contains(key)) leaves=\(metal.leavesSlot(key, in: list)) live=\(metal.liveRows.contains(key)) "
                  + "fresh=\(metal.redrawsFresh.contains(key)) selected=\(list.selectedRowKey == key)")
        }
        slideState("added")
        metal.rowsChanged([key])
        for turn in 0..<6 {
            await settle(metal, subject)
            if turn < 2 { slideState("turn\(turn)") }
        }
        let slid = metal.counters.flushes - start
        print("METALLIVESLIDE flushes=\(slid) live=\(metal.liveRows.contains(key))")
        #expect(metal.liveRows.contains(key), "a row moving inside did not turn live")
        #expect(slid <= 16, "\(slid) flushes in 6 turns while a kept row moved inside")
        inner.removeAnimation(forKey: "test.slide")
    }

    /// A kept row that leaves its slot (here the selection, hidden as a drag hides the row it carries) is drawn by its
    /// own view alone, however that view moves: the Metal list does not look at it on every turn.
    ///
    /// Regression: the recheck looked at every kept row whose view moved, and a row the Metal list never draws never
    /// said it was live, so each turn looked again: n50 drag on cmux19, 4,753 flushes in 436 frames, main thread p95 a
    /// whole frame (8.3 ms, old 4.6); n500 stream 7,020 flushes in 1,237 frames (r19).
    @Test func aKeptRowThatLeavesItsSlotIsNotLookedAtEveryTurn() async throws {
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
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        list.hoveredKey = nil
        subject.model.click(WorkspaceID(id))
        list.reload(animated: false)
        await settle(metal, subject)
        try #require(list.selectedRowKey == key, "the row is not selected")
        list.suppressed = [key]
        await settle(metal, subject)
        try #require(metal.leavesSlot(key, in: list), "the hidden row does not leave its slot")
        let layer = try #require(list.rowViews[key]?.layer, "the selected row has no view of its own")

        // The card's lift: a scale on the row's own layer, which is not the list's row motion.
        let lift = CABasicAnimation(keyPath: "transform.scale")
        lift.duration = 5
        layer.add(lift, forKey: "test.lift")
        let before = metal.counters.flushes
        metal.rowsChanged([key])
        for _ in 0..<6 { await settle(metal, subject) }
        let flushes = metal.counters.flushes - before
        print("METALLIVELEAVES flushes=\(flushes) live=\(metal.liveRows.contains(key))")
        #expect(flushes <= 16, "\(flushes) flushes in 6 turns while a row that leaves its slot moved")
        layer.removeAnimation(forKey: "test.lift")
        list.suppressed = []
    }

    @Test func aPressedMoreButtonShowsTheRowsOwnViewUntilItIsReleased() async throws {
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
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        // The app's sidebar has a context menu, which is what gives a row its more button (`onMore`); the bench has none.
        list.contextMenuProvider = { _ in nil }
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        list.hoveredKey = key
        await settle(metal, subject)
        let row = try #require(list.rowViews[key] as? WorkspaceRowView, "the hovered row has no view of its own")
        list.layoutSubtreeIfNeeded()
        row.layoutSubtreeIfNeeded()
        let more = try #require(row.moreSlot.made, "the hovered row made no more button")
        func shows() -> Bool { row.layer?.isHidden == false }
        await settle(metal, subject)
        // The hovered row is drawn by its own view, as today's list draws it (`drawsHoverWithItsView`).
        #expect(metal.liveRows.contains(key) && shows(), "the hovered row is not drawn by its own view")

        more.hover.state.pressed = true
        await settle(metal, subject)
        await settle(metal, subject)
        print("METALLIVEPRESS lit=\(row.controlsLit) live=\(metal.liveRows.contains(key)) shows=\(shows())")
        #expect(metal.liveRows.contains(key), "a pressed more button did not make its row live")
        #expect(shows(), "the row's own view does not show while its more button is pressed")

        more.hover.state.pressed = false
        await settle(metal, subject)
        #expect(shows(), "the hovered row's own view hid when its button was released")

        // The pointer leaves: the row's hover fill fades on its own view, then the Metal list draws the row again.
        list.setHovered(nil)
        await settleUntilStill(metal, subject, key)
        print("METALLIVERELEASE live=\(metal.liveRows.contains(key)) shows=\(shows())")
        #expect(!metal.liveRows.contains(key), "the row stayed live after its button was released and the pointer left")
        #expect(!shows(), "the row's own view still shows over the row the Metal list draws")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// One owner per slot, checked: a live row whose own view is not shown at its slot draws in Metal, its view hidden,
    /// until its view is back at its slot; then the row is its view's again. Never an empty slot, never two drawings.
    /// Regression: a spinning row whose group folded and opened had a view that never showed, and the Metal list, taking
    /// the row as its view's, left an empty slot that stayed (r20, n50 collapse on cmux23).
    @Test func aLiveRowWhoseViewIsOutOfPlaceDrawsInMetalUntilItsViewIsBack() async throws {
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
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        list.hoveredKey = key
        await settle(metal, subject)
        await settle(metal, subject)
        let row = try #require(list.rowViews[key], "the hovered row has no view of its own")
        let slot = try #require(list.displayed.row(for: key).map { list.frame(for: $0) }, "the hovered row is not listed")
        let engine = metal.view.engine
        func items() -> Int { engine.lastFrame.rows.first { $0.id == "w:" + id }?.display.items.count ?? -1 }
        func shows() -> Bool { row.layer?.isHidden == false && !row.isHidden }
        let leftToView = items()
        try #require(metal.liveRows.contains(key) && shows() && row.frame == slot, "the hovered row is not drawn by its own view")
        let fallbacks = metal.counters.liveFallbacks

        // The view is left 160 pt off its slot; the row draws again.
        row.frame = slot.offsetBy(dx: 0, dy: 160)
        metal.rowsChanged([key])
        metal.flush()
        engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        let drawnHere = items()
        print("METALOWNER leftToView=\(leftToView) drawnHere=\(drawnHere) fallbacks=\(metal.counters.liveFallbacks - fallbacks) "
              + "inMetal=\(metal.drawnByMetal.contains(key))")
        #expect(drawnHere > leftToView, "the Metal list left the slot of a row whose view is off its slot")
        #expect(metal.drawnByMetal.contains(key), "the row drawn in Metal is not marked so")
        #expect(engine.lastFrame.blankRows == 0, "a visible row drew nothing")
        metal.flush()
        #expect(row.layer?.isHidden == true, "the row's view shows while the Metal list draws the row")
        #expect(row.frame == slot, "the row's view was not put back at its slot")

        // Back at its slot, the view draws the row again, and the Metal list leaves the slot to it.
        await settle(metal, subject)
        await settle(metal, subject)
        print("METALOWNER back items=\(items()) shows=\(shows()) inMetal=\(metal.drawnByMetal.contains(key))")
        #expect(shows(), "the row's view did not show again once back at its slot")
        #expect(!metal.drawnByMetal.contains(key), "the Metal list still draws a row its view shows")
        #expect(items() == leftToView, "the Metal list still draws the row under its view")
        list.setHovered(nil)
    }

    /// A kept row's view that something shows again outside a flush (a dequeue, a reload: `isHidden = false` shows its
    /// layer) hides again before the turn's commit, even with nothing due: the Metal list draws that row.
    @Test func aKeptRowsViewShownOutsideAFlushHidesBeforeTheCommit() async throws {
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
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        list.hoveredKey = nil
        subject.model.click(WorkspaceID(id))
        list.reload(animated: false)
        await settle(metal, subject)
        await settleUntilStill(metal, subject, key)
        try #require(list.selectedRowKey == key, "the row is not selected")
        let row = try #require(list.rowViews[key], "the selected row has no view of its own")
        try #require(!metal.liveRows.contains(key) && row.layer?.isHidden == true, "the selected row's view shows while still")

        // Shown again as a dequeue shows a view, with nothing due in the Metal list.
        row.isHidden = true
        row.isHidden = false
        let flushes = metal.counters.flushes
        Self.spin(0.03)
        print("METALOWNERTURN hidden=\(row.layer?.isHidden == true) flushes=\(metal.counters.flushes - flushes)")
        #expect(row.layer?.isHidden == true, "a kept row's view shown outside a flush still shows over the row the Metal list draws")
    }

    /// Settles until `key`'s row is no longer live (its animations ended and the list's timer drew it again), at most 2 s.
    private func settleUntilStill(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject, _ key: SidebarRowKey) async {
        var turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 40 && metal.liveRows.contains(key)
    }

    /// Runs the main run loop for `seconds`: `RunLoop.run(until:)` cannot be called from an async function itself.
    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// One turn of the app: the run loop runs, then the test suspends so the main queue drains (the recheck's
    /// `DispatchQueue.main.async`, the live rows' end timer, a hover state's delivery). Spinning the run loop alone runs
    /// none of them: the test itself is a job on the main queue, which does not drain inside it.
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
