import AppKit
import CmuxNextBridge
import Testing

/// A tab held and dragged along a strip: its card is under the pointer on every frame, also on the frame the tab it
/// passes gives it a new slot.
///
/// 2026-12-08, a film of a held reorder on a busy app: after five refreshes with no frame the pointer was 79 pt on
/// and the card had a new slot; the card stood 79 pt behind the pointer and crept after it. A new slot is a jump of
/// the card's motion model: the card stays where it was drawn and springs to its new place. The pointer's own travel
/// since the last frame was part of that jump, so it was sprung too.
///
/// Want: on a new slot the card is where the pointer holds it at once; only what the slot changed, its row and its
/// size, springs.
///
/// The seam is the card's motion model (`TabDragGhostMotion`) with the rects the drag gives it
/// (`TabDragGeometry.inlineRect`), stepped at 120 Hz. Not asked here: the refreshes that drew no frame.
@MainActor @Suite struct TabDragCardFollowsPointerTests {
    static let tab = CGSize(width: 120, height: 30)
    static let grab = CGPoint(x: 45, y: 15)
    static let row = CGRect(x: 300, y: 500, width: 120, height: 30)

    /// The card's rect over `slot` with the pointer at `x`.
    static func rect(pointer x: CGFloat, slot: CGRect) -> CGRect {
        TabDragGeometry.inlineRect(pointer: CGPoint(x: x, y: slot.midY), grabOffset: grab, tabSize: tab, slot: slot)
    }

    /// The card at rest over `slot`, following a pointer at `x`.
    static func card(over slot: CGRect, pointer x: CGFloat) -> TabDragGhostMotion {
        var motion = TabDragGhostMotion(rect: rect(pointer: x, slot: slot), cardness: 0)
        motion.setTarget(rect(pointer: x, slot: slot), cardness: 0, jump: false, pointerX: x)
        return motion
    }

    @Test func aNewSlotOfTheSameSizeLeavesTheCardUnderThePointer() {
        var motion = Self.card(over: Self.row, pointer: 350)
        // Five refreshes with no frame: the pointer is 79 pt on, and the tab it passed gave the card the next slot.
        let target = Self.rect(pointer: 429, slot: Self.row.offsetBy(dx: 120, dy: 0))
        motion.setTarget(target, cardness: 0, jump: true, pointerX: 429)
        let behind = target.minX - motion.presentedRect.minX
        #expect(abs(behind) < 0.01, "the card is \(behind) pt behind the pointer on the new slot's first frame")
        #expect(motion.presentedRect.size == target.size)
        // Nothing is left to spring: a frame later it is where it was.
        _ = motion.step(1.0 / 120)
        #expect(abs(motion.presentedRect.minX - target.minX) < 0.01, "the card moved \(motion.presentedRect.minX - target.minX) pt with the pointer still")
    }

    @Test func aNewSlotOfAnotherSizeSpringsOnlyItsSize() {
        var motion = Self.card(over: Self.row, pointer: 350)
        let wider = CGRect(x: 420, y: 500, width: 200, height: 30)
        // Where the pointer holds the card at its old size, and where the new slot wants it.
        let held = Self.rect(pointer: 429, slot: Self.row), target = Self.rect(pointer: 429, slot: wider)
        motion.setTarget(target, cardness: 0, jump: true, pointerX: 429)
        let first = motion.presentedRect
        #expect(abs(first.minX - held.minX) < 0.01, "the card's first frame is at \(first.minX), the pointer holds it at \(held.minX)")
        #expect(abs(first.width - held.width) < 0.01, "the card's first frame is \(first.width) wide, it was \(held.width)")
        var frames = 0
        while motion.step(1.0 / 120), frames < 1200 { frames += 1 }
        let rest = motion.presentedRect
        #expect(abs(rest.minX - target.minX) < 0.5, "the card rests at \(rest.minX), its slot's rect is at \(target.minX)")
        #expect(abs(rest.width - target.width) < 0.5, "the card rests \(rest.width) wide, its slot is \(target.width)")
    }

    /// A card that folds from the floating preview into a row still springs there from where it is, as before.
    @Test func aCardEnteringARowStillSpringsFromWhereItIs() {
        let floating = CGRect(x: 310, y: 380, width: 120, height: 30)
        var motion = TabDragGhostMotion(rect: floating, cardness: 1)
        motion.setTarget(floating, cardness: 1, jump: false, pointerX: 350)
        motion.setTarget(Self.rect(pointer: 429, slot: Self.row), cardness: 0, jump: true, pointerX: 429)
        #expect(abs(motion.presentedRect.minX - floating.minX) < 0.01, "the card jumped to \(motion.presentedRect.minX) on entering the row")
        #expect(abs(motion.presentedRect.minY - floating.minY) < 0.01, "the card jumped to y \(motion.presentedRect.minY) on entering the row")
    }
}
