import CmuxNextDesign
import CmuxNextDesignTokens
import Foundation
import Testing

/// `appearance.statusIndicator.pulse` `stepped` draws the studio-app look's reference pulse
/// (`status-pulse 2s`: 0-40 % at 1, 50-90 % at 0.5, each leg `steps(6)`): a discrete keyframe list,
/// one more key time than values, each value held until the next key time.
struct MotionSteppedPulseTests {
    @Test func theReferenceHoldsThenStepsSixTimesEachWay() {
        let frames = MotionSteppedPulse.reference
        #expect(frames.keyTimes.count == frames.values.count + 1)
        #expect(frames.keyTimes.first == 0 && frames.keyTimes.last == 1)
        #expect(zip(frames.keyTimes, frames.keyTimes.dropFirst()).allSatisfy { $0 < $1 })
        let expected: [Double] = [1, 11.0 / 12, 10.0 / 12, 9.0 / 12, 8.0 / 12, 7.0 / 12, 0.5,
                                  7.0 / 12, 8.0 / 12, 9.0 / 12, 10.0 / 12, 11.0 / 12]
        #expect(frames.values.count == expected.count)
        for (value, want) in zip(frames.values, expected) { #expect(abs(value - want) < 1e-9) }
        // Full until the first jump at 40 % + one step, half from 50 % until 90 % + one step.
        #expect(abs(frames.keyTimes[1] - (0.4 + 0.1 / 6)) < 1e-9)
        #expect(abs(frames.keyTimes[6] - 0.5) < 1e-9)
        #expect(abs(frames.keyTimes[7] - (0.9 + 0.1 / 6)) < 1e-9)
        #expect(MotionSteppedPulse.period == 2)
    }

    /// The 2 Hz cap (`MotionLoop.shortestFlashCycle`): one dim-and-back takes the whole 2 s period, and
    /// no step moves the opacity by more than a twelfth.
    @Test func noStepFlashes() {
        let values = MotionSteppedPulse.reference.values
        #expect(MotionSteppedPulse.period >= MotionLoop.shortestFlashCycle)
        #expect(zip(values, values.dropFirst()).allSatisfy { abs($0 - $1) <= 1.0 / 12 + 1e-9 })
    }
}
