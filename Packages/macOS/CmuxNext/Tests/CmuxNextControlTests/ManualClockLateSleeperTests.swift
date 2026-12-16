import CmuxNextWakeupsTestSupport
import Testing

/// A sleep that comes late is still found (tip Swift suite, 2026-12-13): on a loaded runner the code under test can
/// take seconds to reach its sleep on the manual clock, and `waitForSleeper` gave up after a 2.5 s wall-clock guess
/// ("no timer went to sleep on the manual clock within 2.5 seconds", QuitStepLimiterTests, WakeupsStateMachinesTests).
/// The wait ends on the sleep itself.
@Suite(.timeLimit(.minutes(1))) struct ManualClockLateSleeperTests {
    @Test func aSleepThatComesAfterThreeSecondsIsStillFound() async throws {
        let clock = ManualClock()
        let late = Task {
            // concurrency-allow: stands in for a loaded runner's delay before the code under test reaches its sleep.
            try await Task.sleep(for: .seconds(3))
            try await clock.sleep(for: .milliseconds(100))
        }
        try await clock.waitForSleeper()
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .milliseconds(100))
        try await late.value
    }
}
