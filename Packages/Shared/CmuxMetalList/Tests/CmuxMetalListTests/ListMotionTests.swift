@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import Testing

@Suite struct ListMotionTests {
    @Test func springsSettleOnTargetWithinTheirResponse() {
        for spring in [ListSpring.critical(0.25), .snappy, .smooth, .bouncy, ListSpring(stiffness: 300, damping: 30)] {
            var value = ListAnimatedValue(0)
            value.animate(to: 100, curve: .spring(spring), now: 0)
            var time = 0.0
            var peak = 0.0
            while value.isAnimating, time < 5 {
                time += 1.0 / 120
                value.step(to: time)
                peak = max(peak, value.value)
            }
            #expect(!value.isAnimating)
            #expect(value.value == 100)
            // Settles in a few responses, never runs for seconds.
            #expect(time < spring.response * 4 + 0.2)
            // A critically damped spring never overshoots.
            if spring.dampingFraction >= 1 { #expect(peak <= 100.0001) }
        }
    }

    @Test func timingCurvesHitTheirEndsAndAreMonotonic() {
        for curve in [ListBezier.linear, .easeIn, .easeOut, .easeInOut, .standard] {
            #expect(curve.value(at: 0) == 0)
            #expect(curve.value(at: 1) == 1)
            var last = 0.0
            for step in 1...100 {
                let y = curve.value(at: Double(step) / 100)
                #expect(y >= last - 1e-6)
                last = y
            }
        }
        var value = ListAnimatedValue(1)
        value.animate(to: 0, curve: .timing(duration: 0.2, .easeOut), now: 10)
        value.step(to: 10.1)
        #expect(value.value > 0 && value.value < 1)
        value.step(to: 10.2)
        #expect(value.value == 0 && !value.isAnimating)
    }

    @Test func aRetargetedSpringKeepsItsVelocity() {
        var value = ListAnimatedValue(0)
        value.animate(to: 100, curve: .spring(.smooth), now: 0)
        value.step(to: 0.05)
        let velocity = value.velocity
        #expect(velocity > 0)
        value.animate(to: 50, curve: .spring(.smooth), now: 0.05)
        #expect(value.velocity == velocity)
    }

    @MainActor @Test func reorderedRowsSpringFromWhereTheyWereToTheirNewSlots() {
        var fixture = ListFixture.make(count: 50)
        let engine = makeEngine(fixture, motion: .default)
        _ = engine.frame(at: 1)
        // Move the first pinned row to the end of the pins.
        let pins = fixture.workspaces.prefix { $0.pinned }
        let moved = fixture.workspaces.remove(at: 0)
        fixture.workspaces.insert(moved, at: pins.count - 1)
        let before = engine.lastFrame.rows.first { $0.id == moved.id }!.origin.y
        engine.apply(fixture.snapshot(), animated: true)
        let start = engine.frame(at: 1.0001)
        // The first frame after the change draws it where it was, not at its new slot.
        let drawnAtStart = start.rows.first { $0.id == moved.id }!.origin.y
        #expect(abs(drawnAtStart - before) < 1)
        #expect(engine.hasMotion)
        var time = 1.0001
        while engine.hasMotion, time < 4 { time += 1.0 / 120; _ = engine.frame(at: time) }
        #expect(!engine.hasMotion)
        let settled = engine.lastFrame.rows.first { $0.id == moved.id }!
        #expect(abs(settled.origin.y - before - CGFloat(pins.count - 1) * 44) < 0.01)
    }

    @MainActor @Test func collapsingAGroupFadesItsRowsAndTurnsItsChevron() {
        let fixture = ListFixture.make(count: 50)
        let engine = makeEngine(fixture, motion: .default, height: 2_000)
        let group = fixture.groups.first { !$0.collapsed }!
        let header = "group:\(group.id)"
        let members = fixture.workspaces.filter { $0.groupID == group.id && !$0.pinned }.map(\.id)
        #expect(!members.isEmpty)
        _ = engine.frame(at: 1)
        var collapsed = Set(fixture.groups.filter(\.collapsed).map(\.id))
        collapsed.insert(group.id)
        engine.apply(fixture.snapshot(collapsed: collapsed), animated: true)
        let mid = engine.frame(at: 1.05)
        // The members are still drawn, fading out; the header's chevron is part-way through its turn.
        let fading = mid.rows.filter { members.contains($0.id) && $0.index == nil }
        #expect(fading.count == members.count)
        #expect(fading.allSatisfy { $0.opacity < 1 && $0.opacity > 0 })
        let chevron = mid.rows.first { $0.id == header }?.overrides[ListTag("chevron")]
        #expect(chevron != nil)
        if let chevron { #expect(chevron.rotation > 0 && chevron.rotation < .pi / 2) }
        var time = 1.05
        while engine.hasMotion, time < 4 { time += 1.0 / 120; _ = engine.frame(at: time) }
        #expect(!engine.hasMotion)
        #expect(!engine.lastFrame.rows.contains { members.contains($0.id) })
        // An idle list asks for no frames.
        #expect(!engine.needsDisplay)
    }

    @MainActor @Test func aNewBadgeFadesInAndTheSelectionHighlightMoves() {
        var fixture = ListFixture.make(count: 50)
        let engine = makeEngine(fixture, motion: .default)
        let first = engine.frame(at: 1)
        let rows = first.rows.compactMap(\.row).filter { $0.kind == ListFixture.RowKind.workspace }
        let quiet = rows.first { ($0.content(as: ListFixture.Workspace.self)?.unread ?? 1) == 0 }!
        fixture.apply([.unread(id: quiet.id, 3)])
        engine.apply(fixture.snapshot(), animated: true)
        let fading = engine.frame(at: 1.02).rows.first { $0.id == quiet.id }!.overrides[ListTag("unread")]
        #expect(fading != nil && fading!.opacity < 1)

        engine.setSelection([rows[0].id], animated: false)
        _ = engine.frame(at: 2)
        let from = engine.lastFrame.highlights.first { $0.kind == .selection }!.highlight.frame
        engine.setSelection([rows[3].id], animated: true)
        let moving = engine.frame(at: 2.01).highlights.first { $0.kind == .selection }!.highlight.frame
        let to = engine.lastFrame.rows.first { $0.id == rows[3].id }!.frame
        #expect(moving.minY > from.minY && moving.minY < to.minY)
    }
}

@Suite struct ListDragTests {
    /// Group A (header + a0...a2), group B (header + b0, b1), loose (l0).
    func groups() -> ListSnapshot {
        func row(_ id: String) -> ListRow { ListRow(id: id, content: id) }
        return ListSnapshot(sections: [
            ListSection(id: "A", header: ListRow(id: "hA", kind: 1, content: "A", acceptsInto: true),
                        rows: ["a0", "a1", "a2"].map(row)),
            ListSection(id: "B", header: ListRow(id: "hB", kind: 1, content: "B", acceptsInto: true),
                        rows: ["b0", "b1"].map(row)),
            ListSection(id: "loose", rows: [row("l0")]),
        ])
    }

    final class FixedPresenter: ListRowPresenter {
        func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat { 40 }
        func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat { 40 }
    }

    /// Group rows stay in groups: a row may not land before a group's header (that is between groups); it goes to
    /// the end of the group above instead. Headers never go into other headers.
    final class GroupRules: ListDragDelegate {
        var dropped: ListDropTarget?
        var exited = 0
        func listDragExited(_ row: ListRow) { exited += 1 }
        func listValidateDrop(_ proposal: ListDropProposal, dragging: ListItem, over: ListItem) -> ListDropProposal? {
            if dragging.isHeader && proposal.region == .into { return nil }
            if !dragging.isHeader, over.isHeader, proposal.region == .before {
                return ListDropProposal(rowID: over.row.id, region: .into)
            }
            return proposal
        }
        func listPerformDrop(_ row: ListRow, at target: ListDropTarget) { dropped = target }
    }

    @MainActor func engine(_ rules: GroupRules) -> ListLayoutEngine {
        let engine = ListLayoutEngine(presenter: FixedPresenter(), motion: .none)
        engine.backgroundLayout = false
        engine.dragDelegate = rules
        engine.setViewport(width: 200, height: 1_000, scale: 2)
        engine.apply(groups(), animated: false)
        _ = engine.frame(at: 1)
        return engine
    }

    @Test func regionsSplitRowsByWhatTheyAccept() {
        #expect(ListDragMath.region(fraction: 0.2, acceptsInto: false) == .before)
        #expect(ListDragMath.region(fraction: 0.6, acceptsInto: false) == .after)
        #expect(ListDragMath.region(fraction: 0.2, acceptsInto: true) == .before)
        #expect(ListDragMath.region(fraction: 0.5, acceptsInto: true) == .into)
        #expect(ListDragMath.region(fraction: 0.9, acceptsInto: true) == .after)
    }

    @Test func autoscrollRampsNearTheEdges() {
        #expect(ListDragMath.autoscrollVelocity(pointerY: 300, viewportHeight: 600) == 0)
        let near = ListDragMath.autoscrollVelocity(pointerY: 30, viewportHeight: 600)
        let edge = ListDragMath.autoscrollVelocity(pointerY: 0, viewportHeight: 600)
        let past = ListDragMath.autoscrollVelocity(pointerY: -40, viewportHeight: 600)
        #expect(near < 0 && edge < near && past < edge)
        #expect(ListDragMath.autoscrollVelocity(pointerY: 590, viewportHeight: 600) > 0)
    }

    @Test func aCollectionViewsBandsSitInsideTheInsets() {
        let band = ListAutoscrollBand.collectionView
        let bottom: CGFloat = 723
        let at = { (y: CGFloat) in ListDragMath.autoscrollVelocity(pointerY: y, visibleTop: 100, visibleBottom: bottom,
                                                                    band: band) }
        // The visible edge is the bottom band's speed, and deeper is faster.
        #expect(at(bottom) == band.bottomMaxSpeed)
        #expect(at(bottom - 35) < at(bottom - 20) && at(bottom - 20) < at(bottom))
        // The top band sits under the top inset, scrolling up.
        #expect(at(150) < 0)
        #expect(at(190) == 0)
    }

    /// The phone's Workspaces layout: an 874 pt viewport whose bottom inset is the tab bar's safe area (83.5) and the
    /// compose room (68), a visible bottom of 723 pt. The UIKit list began scrolling with the finger at 661-667 pt and
    /// scrolled 71-75 pt before the drop left it over the composer (about 720 pt); the Metal list's band began at 643
    /// (80 pt fitted against the composer's text field at 741, applied from 723) and scrolled 158-164.
    @Test func aCollectionViewsBottomBandStartsWhereTheUIKitListsDidOnThePhone() {
        let band = ListAutoscrollBand.collectionView
        let bottom: CGFloat = 874 - (83.5 + 68)
        let at = { (y: CGFloat) in ListDragMath.autoscrollVelocity(pointerY: y, visibleTop: 116, visibleBottom: bottom,
                                                                    band: band) }
        // Where the UIKit list had not moved yet, the Metal list scrolled at 350-440 pt/s. The band now begins 55 pt
        // above the visible bottom (722.5 here), where the UIKit list began on a replayed path.
        #expect(at(663) == 0)
        #expect(at(667) == 0)
        #expect(at(680) > 0)
        // The top band is unchanged.
        #expect(abs(at(116 + 40) - -700) < 0.001)
    }

    /// The UIKit list's bottom band on one finger path replayed into both lists (WorkspacesMetalDragReplayUITests'
    /// autoscroll at 47d300c8 and 31ac82a1, 36 pt/s toward the composer): it moved at about 40 pt/s as the finger
    /// entered, 55 pt above the visible bottom, and 151, about 520 and 932-942 pt/s 12, 36 and 57 pt deep. The linear
    /// 50 pt band before it was still at rest there and reached 158 pt/s 9 pt deep, so the Metal list fell 11-14 pt
    /// behind in the first half second. Both ramps scroll the same distance across the band, keeping a 400 pt/s drag's.
    @Test func aCollectionViewsBottomBandRampsAsTheUIKitListsDidOnAReplayedPath() {
        let band = ListAutoscrollBand.collectionView
        let bottom: CGFloat = 874 - (83.5 + 68)
        let at = { (y: CGFloat) in ListDragMath.autoscrollVelocity(pointerY: y, visibleTop: 116, visibleBottom: bottom,
                                                                    band: band) }
        let entry = bottom - 55
        #expect(at(entry) == 0)
        #expect(abs(at(entry + 0.01) - 40) < 1, "it starts moving, not from rest")
        // The measured speeds, within 10% (the video's frames measure them to a few pt/s).
        for (depth, uikit) in [(12.0, 151.0), (36, 520), (55, 900)] as [(CGFloat, CGFloat)] {
            #expect(abs(at(entry + depth) - uikit) < uikit * 0.1, "\(depth) pt deep: \(at(entry + depth)) against \(uikit)")
        }
        // The same distance across the band as the 50 pt linear ramp (875 pt/s at the bottom) it replaced.
        var distance: CGFloat = 0
        var y = entry
        while y < bottom { distance += at(y + 0.05) * 0.1; y += 0.1 }
        #expect(abs(distance - 875 * 50 / 2) < 875 * 50 / 2 * 0.02)
    }

    /// The finger over a view laid on the list (the composer): no place, no autoscroll, the lifted row following the
    /// finger; letting go there puts the row back. The Metal list kept the last pointer in the band and scrolled to the
    /// list's end (WorkspacesMetalParityUITests at 669787e2); the UIKit list stopped and sent the row back.
    @MainActor @Test func aDragThatLeavesTheListStopsScrollingAndLosesItsPlace() {
        let rules = GroupRules()
        let engine = engine(rules)
        engine.setViewport(width: 200, height: 300, scale: 2)
        engine.contentInsetBottom = 100
        engine.autoscrollBand = .collectionView
        _ = engine.frame(at: 2)
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 190))
        #expect(engine.dropTarget != nil)
        #expect(engine.autoscroll(frameSeconds: 1.0 / 60))
        engine.dragExited()
        #expect(engine.dragIsOutside && rules.exited == 1)
        #expect(engine.dropTarget == nil, "no place off the list")
        #expect(!engine.autoscroll(frameSeconds: 1.0 / 60), "no autoscroll off the list")
        engine.moveDragOutside(to: CGPoint(x: 60, y: 250))
        #expect(engine.dragPointer == CGPoint(x: 60, y: 250), "the lifted row follows the finger")
        #expect(!engine.autoscroll(frameSeconds: 1.0 / 60))
        // Back over the list: the place and the autoscroll return.
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 190))
        #expect(!engine.dragIsOutside && engine.dropTarget != nil)
        #expect(engine.autoscroll(frameSeconds: 1.0 / 60))
        // Off it again and let go: no drop, the row goes back.
        engine.dragExited()
        engine.endDrag(drop: true)
        #expect(rules.dropped == nil)
        #expect(!engine.dragIsOutside && !engine.isDragging)
    }

    @MainActor @Test func aDragNearTheBottomInsetScrollsOnlyWithInsetBands() {
        func scrolls(_ band: ListAutoscrollBand?) -> Bool {
            let engine = engine(GroupRules())
            engine.setViewport(width: 200, height: 300, scale: 2)
            engine.contentInsetBottom = 100
            engine.autoscrollBand = band
            _ = engine.frame(at: 2)
            #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
            // 10 pt above the visible bottom (200), 100 pt above the viewport's.
            _ = engine.moveDrag(to: CGPoint(x: 50, y: 190))
            return engine.autoscroll(frameSeconds: 1.0 / 60)
        }
        #expect(!scrolls(nil))
        #expect(scrolls(.collectionView))
    }

    @MainActor @Test func aRowDraggedAcrossAGroupBoundaryLandsByTheHostsRules() {
        let rules = GroupRules()
        let engine = engine(rules)
        // Rows are 40 pt: hA 0, a0 40, a1 80, a2 120, hB 160, b0 200, b1 240, l0 280.
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        // The pointer holds a0 20 pt below its top, so the lifted row's centre is at the pointer's y.
        // Without a0, hB sits at 120...160: its top quarter is "before hB", redirected into B (first in B).
        var target = engine.moveDrag(to: CGPoint(x: 50, y: 125))
        #expect(target?.proposal == ListDropProposal(rowID: "hB", region: .into))
        #expect(target?.sectionID == "B")
        // Remaining rows: hA a1 a2 hB b0 b1 l0; into hB is slot 4 (after the header).
        #expect(target?.insertionIndex == 4)
        // The bottom half of b0 (160...200 without a0): after b0, still B.
        target = engine.moveDrag(to: CGPoint(x: 50, y: 190))
        #expect(target?.proposal == ListDropProposal(rowID: "b0", region: .after))
        #expect(target?.sectionID == "B")
        #expect(target?.insertionIndex == 5)
        // The gap opened at b0's end: b1 moved down by a row, a1 moved up into a0's place.
        let frame = engine.frame(at: 2)
        #expect(frame.rows.first { $0.id == "a1" }?.origin.y == 40)
        #expect(frame.rows.first { $0.id == "b1" }?.origin.y == 240)
        #expect(frame.rows.first { $0.isLifted }?.id == "a0")
        engine.endDrag(drop: true)
        #expect(rules.dropped?.insertionIndex == 5)
        #expect(!engine.isDragging)
    }

    @MainActor @Test func aHeaderCannotDropIntoAnotherHeader() {
        let rules = GroupRules()
        let engine = engine(rules)
        #expect(engine.beginDrag(rowID: "hA", at: CGPoint(x: 50, y: 20)))
        // Over hB's middle (hB at 120...160 without hA): refused, so no target and the gap stays put.
        let target = engine.moveDrag(to: CGPoint(x: 50, y: 140))
        #expect(target == nil)
        engine.endDrag(drop: true)
        #expect(rules.dropped == nil)
    }
}
