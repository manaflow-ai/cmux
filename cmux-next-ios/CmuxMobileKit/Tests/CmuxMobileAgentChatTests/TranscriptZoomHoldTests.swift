@testable import CmuxMobileAgentChat
import CoreGraphics
import Testing

/// A workspace chat's bottom inset while Tabs zooms its page into the grid: the keyboard that leaves
/// with the composer moves nothing until the page moves, and the inset is at rest when it lands.
/// Insets are an iPhone 17 Pro's: 400 pt with the keyboard up, 176 pt at rest; the two-column card
/// is 177 of 402 pt.
@Suite struct TranscriptZoomHoldTests {
    static let keyboardUp: CGFloat = 400
    static let resting: CGFloat = 176
    static let card: CGFloat = 177.0 / 402.0

    @Test func notHeldFollowsTheLiveInset() {
        let hold = TranscriptZoomHold()
        #expect(hold.bottom(live: Self.resting) == Self.resting)
        #expect(!hold.follows(live: Self.resting))
    }

    /// The keyboard leaves in the zoom's first frame, before the page moves: nothing moves.
    @Test func keyboardLeavingBeforeThePageMovesMovesNothing() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        #expect(hold.bottom(live: Self.resting) == Self.keyboardUp)
        let moved = hold.zoomed(drawnScale: 1, cardScale: Self.card)
        #expect(!moved)
        #expect(hold.bottom(live: Self.resting) == Self.keyboardUp)
        #expect(hold.follows(live: Self.resting))
    }

    /// The inset follows the zoom and is the resting one when the page reaches its card.
    @Test func followsTheZoomToTheRestingInsetAtTheCard() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        var last = Self.keyboardUp
        for step in 1...20 {
            let scale = 1 - (1 - Self.card) * CGFloat(step) / 20
            hold.zoomed(drawnScale: scale, cardScale: Self.card)
            let bottom = hold.bottom(live: Self.resting)
            #expect(bottom <= last)
            last = bottom
        }
        #expect(abs(last - Self.resting) < 0.001)
        #expect(!hold.follows(live: Self.resting))
    }

    /// Zooming back to the page keeps the resting inset: the page lands with nothing to catch up.
    @Test func zoomingBackKeepsTheRestingInset() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        hold.zoomed(drawnScale: Self.card, cardScale: Self.card)
        for scale in stride(from: Self.card, through: 1, by: 0.05) {
            let moved = hold.zoomed(drawnScale: scale, cardScale: Self.card)
            #expect(!moved)
            #expect(hold.bottom(live: Self.resting) == Self.resting)
        }
        hold.release()
        #expect(hold.bottom(live: Self.resting) == Self.resting)
    }

    /// A card drawn a rounding off the card's scale still counts as landed.
    @Test func aCardARoundingOffStillLands() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        hold.zoomed(drawnScale: Self.card + 0.001, cardScale: Self.card)
        #expect(hold.bottom(live: Self.resting) == Self.resting)
        #expect(!hold.follows(live: Self.resting))
    }

    /// The keyboard was down: held and live agree, so there is nothing to follow.
    @Test func keyboardDownHasNothingToFollow() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.resting)
        #expect(!hold.follows(live: Self.resting))
        hold.zoomed(drawnScale: 0.7, cardScale: Self.card)
        #expect(hold.bottom(live: Self.resting) == Self.resting)
    }

    /// A hold already running keeps the inset it began with.
    @Test func aSecondHoldKeepsTheFirstInset() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        hold.hold(Self.resting)
        #expect(hold.held == Self.keyboardUp)
    }

    /// Without a card scale the inset catches up as soon as the page moves, never before.
    @Test func withoutACardScaleItCatchesUpWhenThePageMoves() {
        var hold = TranscriptZoomHold()
        hold.hold(Self.keyboardUp)
        let still = hold.zoomed(drawnScale: 1, cardScale: nil)
        #expect(!still)
        #expect(hold.bottom(live: Self.resting) == Self.keyboardUp)
        let moved = hold.zoomed(drawnScale: 0.98, cardScale: nil)
        #expect(moved)
        #expect(hold.bottom(live: Self.resting) == Self.resting)
    }
}
