#if os(iOS) && DEBUG  // The keyboard pin probe exists only in DEBUG builds of the iPhone app.
import CoreGraphics
import Testing
@testable import CmuxMobileShell

/// The meters behind KeyboardToggleInterruptUITests' `fj` (a jump) and `fbl` (frames below rest).
/// Their readings come one per display frame: when it was read, its display frame, the field's
/// bottom edge, and the keyboard as drawn or nil where the keyboard read was the end a notification
/// had just announced.
@Suite struct FieldStepMeterTests {
    private func jumps(_ readings: [(Double, CGFloat, CGFloat?)]) -> FieldStepMeter {
        var meter = FieldStepMeter()
        for (time, field, keyboard) in readings {
            meter.add(time: time, frame: time, bottom: field, keyboardTop: keyboard)
        }
        return meter
    }

    /// iOS 26.5, dark, a hide reversed into a show: the frame read the keyboard at the show's end
    /// (566) while it was drawn far lower, and the field riding it 28 pt above counted as a jump.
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

    /// iOS 26.5, a show dismissed at once, no keyboard ever drawn: the main thread stalled, two reads
    /// came 0.02 s apart for display frames 0.12 s apart, and the field's 86 pt over those frames was
    /// judged as one frame's step.
    @Test func motionAcrossAStalledMainThreadsFramesIsNoJump() {
        var meter = FieldStepMeter()
        let readings: [(Double, Double, CGFloat)] = [
            (33.115, 33.1159, 760.00), (33.300, 33.2084, 706.19), (33.320, 33.3270, 620.39),
            (33.350, 33.3492, 627.27), (33.367, 33.3659, 668.51), (33.383, 33.3826, 692.80),
        ]
        for (time, frame, field) in readings {
            meter.add(time: time, frame: frame, bottom: field, keyboardTop: 874)
        }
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

    private func rest(_ settle: [(CGFloat, Bool, Int)], counting from: Int) -> FieldRestMeter {
        var meter = FieldRestMeter()
        var index = 0
        for (bottom, keyboard, frames) in settle {
            for _ in 0..<frames {
                if index == from { meter.counting = true }
                meter.add(bottom: bottom, keyboardDrawn: keyboard, floor: 840)
                index += 1
            }
        }
        return meter
    }

    /// iOS 27.2 before the fix: a show reversed into a hide drew the field off the screen.
    @Test func aFieldDrawnBelowItsRestCounts() {
        let meter = rest([(840, false, 30), (700, true, 10), (952, false, 1), (1012, false, 1), (900, false, 1), (840, false, 30)],
                         counting: 30)
        #expect(meter.rest == 840)
        #expect(meter.framesBelow == 3)
        #expect(meter.lowest == 1012)
    }

    /// iOS 26.5 on a slim simulator: the bar rested 49 pt higher until the screen's layout finished.
    @Test func theRestIsWhereTheFieldSettlesLowestWithNoKeyboard() {
        let meter = rest([(791, false, 30), (558, true, 40), (840, false, 60)], counting: 30)
        #expect(meter.rest == 840)
        #expect(meter.framesBelow == 0)
    }

    /// A field held still over a drawn keyboard is not its rest.
    @Test func aFieldStillOverTheKeyboardIsNoRest() {
        let meter = rest([(558, true, 60)], counting: 0)
        #expect(meter.rest == nil)
    }

    /// A field left still below the safe area after a toggle is below rest, not a new rest.
    @Test func aFieldStuckLowerIsBelowRest() {
        let meter = rest([(840, false, 30), (558, true, 10), (900, false, 40)], counting: 30)
        #expect(meter.rest == 840)
        #expect(meter.framesBelow == 40)
    }

    /// A field that creeps under 0.5 pt a frame never stays within 0.5 pt of where it began.
    @Test func aCreepingFieldIsNoRest() {
        var meter = FieldRestMeter()
        for frame in 0..<40 { meter.add(bottom: 800 + CGFloat(frame) * 0.4, keyboardDrawn: false, floor: 840) }
        #expect(meter.rest == nil)
    }
}
#endif
