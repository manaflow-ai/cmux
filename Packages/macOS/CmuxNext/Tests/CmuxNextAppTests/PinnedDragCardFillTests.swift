import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Lucas 2026-12-02 (screenshot of a dragged pinned row "t3"): "when dragging a pinned workspace, the drag/border is not
/// the same as the workspace padding itself", and "make sure that matches the exact same logic/padding as the normal
/// workspace when it is not pinned". The card was cut from the pinned row's whole frame, which runs past its fill by the
/// row inset on both sides, so the card stood out past the row it lifted. A pinned row's card is its fill, at the x and
/// width a workspace row's card has, and it lands back on that fill.
@MainActor @Suite(.serialized, .closesItsWindows)
struct PinnedDragCardFillTests {
    typealias Harness = SidebarHomePinnedDragHarness

    @Test func aPinnedRowsCardIsItsFillAtAWorkspaceRowsInset() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        let pin = try h.item(Harness.pins[1].id)
        #expect(pin.pill.frame == pin.fillFrame, "the pinned row's fill \(pin.pill.frame) is not its fillFrame \(pin.fillFrame)")
        let fill = h.list.convert(pin.fillFrame, from: pin)
        // A workspace row lifts its own frame (`SidebarListLift.blockFrame`): its card's x and width.
        let loose = try #require(h.list.rowViews[.workspace(Harness.loose[0])], "no workspace row")
        let regular = h.list.convert(loose.bounds, from: loose)
        #expect(abs(fill.minX - regular.minX) < 0.01 && abs(fill.width - regular.width) < 0.01,
                "the pinned row's fill \(fill) does not sit where a workspace row's does \(regular)")

        // Straight down a few points: past the drag threshold, still over the row's own slot.
        let start = pin.convert(NSPoint(x: pin.bounds.midX, y: pin.bounds.midY), to: nil)
        pin.mouseDown(with: try h.mouse(.leftMouseDown, at: start))
        for down: CGFloat in [2, 4, 6, 8] {
            pin.mouseDragged(with: try h.mouse(.leftMouseDragged, at: NSPoint(x: start.x, y: start.y - down)))
        }
        let card = try #require(h.lifts.first, "the drag lifted no card")
        let lifted = h.list.convert(card.frame, from: card.superview)
        #expect(abs(lifted.minX - regular.minX) < 0.01 && abs(lifted.width - regular.width) < 0.01,
                "the card \(lifted) is not a workspace row's card \(regular)")
        #expect(abs(lifted.height - fill.height) < 0.01, "the card's height \(lifted.height) is not the row's \(fill.height)")

        pin.mouseUp(with: try h.mouse(.leftMouseUp, at: NSPoint(x: start.x, y: start.y - 8)))
        if let landing = h.lifts.first {
            let destination = h.list.convert(landing.frame, from: landing.superview)
            #expect(abs(destination.minX - fill.minX) < 0.01 && abs(destination.width - fill.width) < 0.01,
                    "the card lands on \(destination), not on the row's fill \(fill)")
        }
        h.finishFlights()
        h.expectEveryRowAtRest("after a pinned row lifted and released on its slot")
    }
}
