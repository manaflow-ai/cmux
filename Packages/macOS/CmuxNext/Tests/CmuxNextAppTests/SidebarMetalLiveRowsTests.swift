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

    @Test func aPressedMoreButtonShowsTheRowsOwnViewUntilItIsReleased() throws {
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
        settle(metal, subject)

        let list = subject.list
        // The app's sidebar has a context menu, which is what gives a row its more button (`onMore`); the bench has none.
        list.contextMenuProvider = { _ in nil }
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        subject.apply([.status(id: id, .idle)])
        list.hoveredKey = key
        settle(metal, subject)
        let row = try #require(list.rowViews[key] as? WorkspaceRowView, "the hovered row has no view of its own")
        list.layoutSubtreeIfNeeded()
        row.layoutSubtreeIfNeeded()
        let more = try #require(row.moreSlot.made, "the hovered row made no more button")
        func shows() -> Bool { row.layer?.isHidden == false }
        settleUntilStill(metal, subject, key)
        #expect(!metal.liveRows.contains(key) && !shows(), "a hovered row with nothing lit is not drawn by the Metal list")

        more.hover.state.pressed = true
        settle(metal, subject)
        settle(metal, subject)
        print("METALLIVEPRESS lit=\(row.controlsLit) live=\(metal.liveRows.contains(key)) shows=\(shows())")
        #expect(metal.liveRows.contains(key), "a pressed more button did not make its row live")
        #expect(shows(), "the row's own view does not show while its more button is pressed")

        more.hover.state.pressed = false
        settleUntilStill(metal, subject, key)
        print("METALLIVERELEASE live=\(metal.liveRows.contains(key)) shows=\(shows())")
        #expect(!metal.liveRows.contains(key), "the row stayed live after its button was released and its fill faded")
        #expect(!shows(), "the row's own view still shows over the row the Metal list draws")
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// Settles until `key`'s row is no longer live (its animations ended and the list's timer drew it again), at most 2 s.
    private func settleUntilStill(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject, _ key: SidebarRowKey) {
        var turns = 0
        repeat {
            settle(metal, subject)
            turns += 1
        } while turns < 40 && metal.liveRows.contains(key)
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
