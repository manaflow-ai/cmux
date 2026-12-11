#if os(iOS) && DEBUG  // The keyboard pin probe exists only in DEBUG builds of the iPhone app.
import CoreGraphics
import Testing
@testable import CmuxMobileShell

/// The jump meter behind KeyboardToggleInterruptUITests' `fj`. Its readings come one per display
/// frame, timed when read, with the keyboard as drawn or nil where the keyboard read was the end
/// frame a notification had just announced.
@Suite struct FieldStepMeterTests {
    private func jumps(_ readings: [(Double, CGFloat, CGFloat?)]) -> FieldStepMeter {
        var meter = FieldStepMeter()
        for (time, field, keyboard) in readings { meter.add(time: time, bottom: field, keyboardTop: keyboard) }
        return meter
    }

    /// iOS 26.5, dark, a hide reversed into a show after the main thread stalled: the late frame
    /// read the keyboard at the show's end (566) while it was drawn halfway down, and the field
    /// riding it 28 pt above counted as a 97 pt jump.
    @Test func theComposerRidingAKeyboardReadAtItsAnnouncedEndIsNoJump() {
        let meter = jumps([
            (0.000, 558.53, 566.58),
            (0.017, 665.84, nil),
            (0.033, 762.40, 789.24),
            (0.050, 736.34, 760.78),
            (0.067, 676.00, 694.88),
            (0.083, 649.99, 666.47),
        ])
        #expect(meter.jumps == 0, "\(meter.log)")
    }

    @Test func aFieldThatStepsWhileTheKeyboardStaysIsAJump() {
        let meter = jumps([
            (0.000, 558.0, 566.0),
            (0.017, 558.0, 566.0),
            (0.033, 840.0, 566.0),
            (0.050, 840.0, 566.0),
        ])
        #expect(meter.jumps == 1, "\(meter.log)")
        #expect(meter.largestJump == 282)
    }

    /// A placeholder reading never hides a jump: the keyboard there is taken from its neighbours.
    @Test func aFieldThatStepsBesideAPlaceholderReadingIsStillAJump() {
        let meter = jumps([
            (0.000, 558.0, 566.0),
            (0.017, 840.0, nil),
            (0.033, 840.0, 566.0),
            (0.050, 840.0, 566.0),
        ])
        #expect(meter.jumps == 1, "\(meter.log)")
    }

    /// The keyboard's placeholder as one frame at its end frame, 100 pt away from both neighbours.
    @Test func aOneFrameKeyboardExcursionIsReadAsItsNeighboursMean() {
        let meter = jumps([
            (0.000, 700.0, 708.0),
            (0.017, 690.0, 874.0),
            (0.033, 680.0, 688.0),
            (0.050, 670.0, 678.0),
        ])
        #expect(meter.jumps == 0, "\(meter.log)")
    }
}
#endif
