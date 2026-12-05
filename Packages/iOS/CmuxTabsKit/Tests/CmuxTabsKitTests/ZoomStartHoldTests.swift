@testable import CmuxTabsKit
import Testing

/// The zoom's start (T29, Aziz 2026-12-05: "a slight hitch in pane grid when zooming in"): the
/// tapped card's page took several frames to build and the curve moved through them at half rate.
struct ZoomStartHoldTests {
    static let frame = 1.0 / 120

    /// The build frame always holds; a page that builds in it starts the curve on the next frame.
    @Test func buildFrameHoldsThenOnTimeFramesMove() {
        var hold = ZoomStartHold()
        #expect(hold.holds(interval: Self.frame, frame: Self.frame))
        #expect(!hold.holds(interval: Self.frame, frame: Self.frame))
    }

    /// Late frames after it hold too (the half-rate start from the recording: 33 ms steps), and
    /// the first on-time frame moves.
    @Test func lateFramesHoldUntilOneComesOnTime() {
        var hold = ZoomStartHold()
        #expect(hold.holds(interval: Self.frame, frame: Self.frame))
        #expect(hold.holds(interval: 0.033, frame: Self.frame))
        #expect(hold.holds(interval: 0.033, frame: Self.frame))
        #expect(!hold.holds(interval: Self.frame, frame: Self.frame))
    }

    /// A page that never settles cannot keep the tap from answering: past `maxHold` it moves.
    @Test func holdIsBounded() {
        var hold = ZoomStartHold()
        #expect(hold.holds(interval: Self.frame, frame: Self.frame))
        var waited = 0.0
        while hold.holds(interval: 0.04, frame: Self.frame) { waited += 0.04 }
        #expect(waited < ZoomStartHold.maxHold)
        #expect(hold.held >= ZoomStartHold.maxHold)
    }

    /// At 60 Hz a 16.7 ms frame is on time.
    @Test func sixtyHertzFramesAreOnTime() {
        var hold = ZoomStartHold()
        _ = hold.holds(interval: 1.0 / 60, frame: 1.0 / 60)
        #expect(!hold.holds(interval: 1.0 / 60, frame: 1.0 / 60))
    }
}
