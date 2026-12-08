import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A pull back past the last space first unfills the ring with the "+" held where it was, then slides the "+" out
/// (Lucas 2026-12-06: "the + does not move, but its progress moves backwards, and after a certain point we start
/// moving the + to the right").
@MainActor @Suite struct SpaceCreateCueTravelTests {
    @Test func goingOutTheDiscSlidesInThenRests() {
        #expect(SpaceCreateCue.travel(fill: 0, peak: 0) == 0)
        #expect(SpaceCreateCue.travel(fill: 0.35, peak: 0.35) > 0.5)
        #expect(SpaceCreateCue.travel(fill: SpaceCreateCue.travelShare, peak: SpaceCreateCue.travelShare) == 1)
        #expect(SpaceCreateCue.travel(fill: 1, peak: 1) == 1)
    }

    @Test func goingBackTheDiscHoldsWhileTheRingUnfills() {
        #expect(SpaceCreateCue.travel(fill: 0.8, peak: 1) == 1)
        #expect(SpaceCreateCue.travel(fill: 0.4, peak: 1) == 1, "the disc holds above the back share")
        #expect(SpaceCreateCue.travel(fill: 0.4, peak: 1) > SpaceCreateCue.travel(fill: 0.4, peak: 0.4) - 0.0001)
    }

    @Test func nearEmptyTheDiscSlidesOut() {
        let half = SpaceCreateCue.travel(fill: SpaceCreateCue.backShare / 2, peak: 1)
        #expect(half > 0 && half < 1)
        #expect(SpaceCreateCue.travel(fill: 0, peak: 1) == 0)
    }

    /// No jump where the pull turns, also for a short pull that never reached the back share.
    @Test func theTurnIsContinuous() {
        for peak in [0.2, 0.5, 1.0] as [CGFloat] {
            let out = SpaceCreateCue.travel(fill: peak, peak: peak)
            let back = SpaceCreateCue.travel(fill: peak - 0.0001, peak: peak)
            #expect(abs(out - back) < 0.01, "peak \(peak): \(out) then \(back)")
        }
    }
}

/// The pull's "+" wears the sidebar's own colors, never the space's (Lucas 2026-12-06: "always keep the + white and
/// not the colour of the dot", then "the colours here are a bit ugly ... blend this in nicer"): the selected row's
/// fill and the secondary text while it fills, the "+" cut out of a text-colored disc when full.
@MainActor @Suite struct SpaceCreateCueColorTests {
    static let look = SpaceCreateCue.Look(fill: CGColor(gray: 1, alpha: 0.1), ink: CGColor(gray: 0.7, alpha: 1),
                                          full: CGColor(gray: 0.95, alpha: 1), cutout: CGColor(gray: 0.08, alpha: 1),
                                          glow: CGColor(gray: 1, alpha: 1))

    @Test func theCueTakesTheSidebarsLook() {
        let cue = SpaceCreateCue()
        cue.place(list: CGRect(x: 0, y: 0, width: 240, height: 600), flipped: true, edge: CGRect(x: 0, y: 0, width: 240, height: 600), look: Self.look)
        cue.show(fill: 0.5)
        #expect(cue.discFill == Self.look.fill)
        #expect(cue.plusInk == Self.look.ink)
        cue.show(fill: 1)
        #expect(cue.isFull)
        #expect(cue.plusInk == Self.look.cutout, "full: the + shows cut out of the text-colored disc")
    }
}
