import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// While a dragged tab is over a strip it is a tab of that strip: as wide as the strip's tabs, as the common browsers
/// do it.
///
/// 2026-12-08, a film of a tab dragged from one pane's strip into another's. Over the other strip the tab kept the
/// width it had in its old one, and the strip held a gap of that width open. A wide tab over a strip of narrower
/// tabs covered the tab it passed whole (a neighbour gone for 3 refreshes); and the drop was a second layout of the
/// strip, since the gap was not the size of the slot: every tab moved again and the dropped tab changed its width.
///
/// Want: the gap is one of the strip's tabs, so no tab stays wholly under the card and the drop changes no width.
/// The card takes the strip's width as it enters, over frames, and is drawn again for the width of each of them, so
/// its mark stays at its leading edge and its title is cut for that width (not a picture scaled to the slot).
///
/// The seams: a strip in a window that is never shown, asked where a drag would drop as the session asks it
/// (`dropHitTest`); the card's rect as the session computes it (`TabDragGeometry.inlineRect`); the card's panel and
/// its motion stepped at 120 Hz. Not asked here: the pixels; and how much of a tab the card covers while that tab is
/// on its way: the gap opens at the tab edge nearest the pointer (`TabDropPointerSlotTests`), so a tab that makes
/// room goes to the place the card stands on at that moment and shows again as the pointer moves on.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabDragIsATabOfItsStripTests {
    /// Two device pixels at 2x and a rounding.
    static let edge: CGFloat = 0.75

    /// A strip of `count` tabs in a window `width` wide that is never shown.
    final class Row {
        let model: TabStripModel
        let view: TabStripView
        let window: NSWindow

        init(count: Int, width: CGFloat) {
            _ = NSApplication.shared
            model = TabStripModel(tabs: TabCloseMotionTests.tabs(count), selectedID: "tab0")
            view = TabStripView(model: model)
            window = NSWindow(contentRect: NSRect(x: 200, y: 150, width: width, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.layoutSubtreeIfNeeded()
        }

        /// The screen point `fraction` of the way along the strip, in its row.
        func point(_ fraction: CGFloat) -> CGPoint {
            window.convertPoint(toScreen: view.convert(CGPoint(x: view.bounds.width * fraction, y: view.bounds.midY), to: nil))
        }

        /// Where the strip's tabs rest on screen (their end places, without the gap), left to right.
        func resting() -> [(id: TabID, span: ClosedRange<CGFloat>)] {
            view.result.slots.compactMap { slot -> (id: TabID, span: ClosedRange<CGFloat>)? in
                guard slot.id != TabStripView.placeholderID, slot.width > 0 else { return nil }
                let local = CGRect(x: view.scrollMapping.viewX(slot.x, isPinned: slot.isPinned), y: 0, width: slot.width, height: 1)
                let frame = window.convertToScreen(view.tabsClip.convert(local, to: nil))
                return (slot.id, frame.minX...frame.maxX)
            }
        }
    }

    /// A tab 220 pt wide, held at its middle, dragged along a strip of four narrower tabs, a point of the pointer's
    /// way at a time: no tab's place is wholly under the card for more than two points of that way. With the gap at
    /// the dragged tab's own width the card covered a tab's place whole for most of the way past it.
    ///
    /// Two points, not none: a card as wide as the tabs can stand exactly on a tab's place for an instant.
    @Test func noTabStaysWhollyUnderTheCardOfAWiderTab() throws {
        let row = Row(count: 4, width: 640)
        defer { row.window.close() }
        let own = CGSize(width: 220, height: 30), grab = CGPoint(x: 110, y: 15)
        let payload = TabDragPayload.tab(id: "dragged", sourceStripID: UUID(), width: own.width)
        let span = try #require(row.view.tabsScreenSpan, "SETUP: the strip's tabs are not on screen")
        let y = row.point(0.5).y
        var asked = 0
        var longest: (id: TabID, points: Int, at: CGFloat)?
        var run: (id: TabID, points: Int)?
        for x in stride(from: span.lowerBound + 1, to: span.upperBound, by: 1) {
            let pointer = CGPoint(x: x, y: y)
            guard let proposal = row.view.dropHitTest(screenPoint: pointer, payload: payload), let slot = proposal.ghostFrame else { continue }
            asked += 1
            let card = TabDragGeometry.inlineRect(pointer: pointer, grabOffset: grab, tabSize: own, slot: slot, strip: proposal.ghostSpan)
            let under = row.resting().first { $0.span.lowerBound >= card.minX - 0.5 && $0.span.upperBound <= card.maxX + 0.5 }?.id
            if let under, under == run?.id {
                run?.points += 1
            } else {
                run = under.map { ($0, 1) }
            }
            if let run, run.points > (longest?.points ?? 0) { longest = (run.id, run.points, x) }
        }
        try #require(asked > 200, "SETUP: the strip answered the drag at \(asked) points of its row")
        let points = longest?.points ?? 0
        #expect(points <= 2, "the place of tab \(String(describing: longest?.id)) is wholly under the card for \(points) pt of the pointer's way, up to x \(String(describing: longest?.at))")
    }

    /// The drop changes no width and moves no other tab: the gap the tab was dragged over is its slot, and the tab is
    /// first shown at that width. Wider and narrower than the strip's tabs.
    @Test(arguments: [220.0, 48.0])
    func theDropChangesNoWidth(_ carried: Double) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            let row = Row(count: 4, width: 640)
            defer { row.window.close() }
            let strip = row.view, id = TabID("dragged")
            let own = CGSize(width: CGFloat(carried), height: 30), grab = CGPoint(x: own.width / 4, y: 15)
            let payload = TabDragPayload.tab(id: id.rawValue, sourceStripID: UUID(), width: own.width)
            let pointer = row.point(0.55)
            let proposal = try #require(strip.dropHitTest(screenPoint: pointer, payload: payload), "SETUP: the strip takes no drop")
            let slot = try #require(proposal.ghostFrame, "SETUP: the strip's proposal has no slot")
            guard case .strip(_, let index, _) = proposal.kind else {
                Issue.record("SETUP: the proposal is no drop on a strip: \(proposal.kind)")
                return
            }
            let gap = try #require(strip.result.slot(TabStripView.placeholderID), "SETUP: the strip holds no gap")
            let before = strip.result.slots.filter { $0.id != TabStripView.placeholderID }
            // The card at rest over the strip, as the session draws it.
            let card = TabDragGeometry.inlineRect(pointer: pointer, grabOffset: grab, tabSize: own, slot: slot, strip: proposal.ghostSpan)

            let settle = strip.dropEnded(committed: proposal, card: card)
            row.model.tabs.insert(TabItem(id: id, title: "Dragged"), at: min(index, row.model.tabs.count))
            row.model.selectedID = id
            strip.syncFromModel()
            settle?(true)
            let cell = try #require(strip.cells[id], "the dropped tab has no cell")
            let rest = try #require(strip.result.slot(id), "the dropped tab has no slot")
            try #require(abs(own.width - rest.width) > 20, "SETUP: the dragged tab (\(own.width)) is as wide as this strip's tabs (\(rest.width))")

            #expect(abs(rest.width - gap.width) < Self.edge, "the dropped tab's slot is \(rest.width) wide, the gap it was dragged over \(gap.width)")
            #expect(abs(rest.x - gap.x) < Self.edge, "the dropped tab's slot is at \(rest.x), the gap it was dragged over at \(gap.x)")
            for was in before {
                let now = try #require(strip.result.slot(was.id), "tab \(was.id) left the strip at the drop")
                #expect(abs(now.x - was.x) < Self.edge, "tab \(was.id) moves at the drop: \(was.x) to \(now.x)")
                #expect(abs(now.width - was.width) < Self.edge, "tab \(was.id) changes its width at the drop: \(was.width) to \(now.width)")
            }
            let first = TabCloseMotionTests.shown(cell, at: TabCloseMotionTests.latestMoveBegin([cell]) ?? CACurrentMediaTime())
            #expect(abs(first.width - rest.width) < Self.edge, "the dropped tab is first shown \(first.width) pt wide, its slot is \(rest.width)")
        }
    }

    /// The card's way from its tab's own width to a strip's, wider and narrower: its width steps on every frame, one
    /// way, never half of it in one, and on every frame its picture is drawn for the width of that frame.
    @Test(arguments: [212.0, 64.0])
    func theCardIsDrawnForItsWidthOnEveryFrameOfItsWayToAStripsWidth(_ strips: Double) throws {
        let row = Row(count: 5, width: 600)
        defer { row.window.close() }
        let id = TabID("tab2"), scale = row.window.backingScaleFactor
        let own = try #require(row.view.cells[id]?.frame.size, "SETUP: the strip shows no tab2")
        let whole = CGFloat(strips) - own.width
        try #require(abs(whole) > 30, "SETUP: the tab is \(own.width) pt wide in its own strip, the other strip's tabs \(strips)")
        let picture = try #require(row.view.dragImage(of: id, size: own)?.image?.cgImage, "SETUP: the strip draws no picture of its tab")
        let ghost = TabDragGhostPanel(tabImage: picture, tabSize: own, grabOffset: CGPoint(x: own.width / 4, y: own.height / 2), aspect: nil,
                                      scale: scale, onGlass: false, source: row.view,
                                      payload: .tab(id: id.rawValue, sourceStripID: row.model.stripID, width: own.width))
        defer { ghost.close() }
        var motion = TabDragGhostMotion(rect: CGRect(x: 400, y: 300, width: own.width, height: own.height), cardness: 0)
        ghost.render(motion)
        motion.setTarget(CGRect(x: 380, y: 420, width: CGFloat(strips), height: own.height), cardness: 0, jump: true)

        var widths = [ghost.layout(motion).tab.width]
        var problems: [String] = []
        var moving = true
        while moving, widths.count < 1200 {
            moving = motion.step(1.0 / 120)
            ghost.render(motion)
            let width = ghost.layout(motion).tab.width, frame = widths.count
            let drawn = TabDragGhostFollowsThemeTests.tabImage(of: ghost)?.width ?? 0, wanted = Int((width * scale).rounded())
            if abs(drawn - wanted) > 1 { problems.append("frame \(frame): the card is \(width) pt wide, its picture is drawn \(drawn) px wide, not \(wanted)") }
            let step = width - widths[frame - 1], left = CGFloat(strips) - widths[frame - 1]
            if abs(left) > 0.5, step * whole <= 0 { problems.append("frame \(frame): the width does not step toward the strip's: \(widths[frame - 1]) to \(width)") }
            if abs(step) > abs(whole) / 2 { problems.append("frame \(frame): the width steps \(step) pt of \(whole) in one frame") }
            widths.append(width)
        }
        #expect(widths.count > 6, "the card took \(widths.count - 1) frames to the strip's width")
        #expect(abs(widths[widths.count - 1] - CGFloat(strips)) < 0.5, "the card rests \(widths[widths.count - 1]) pt wide, the strip's tabs are \(strips)")
        #expect(problems.isEmpty, Comment(rawValue: "\(problems.count) problems\n" + problems.prefix(12).joined(separator: "\n")))
    }
}
