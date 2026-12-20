import Testing
@testable import CmuxNextPhone

/// The Cable helper's run timing (CablePacing, compiled into `cmux-iphone-cable`): a run lasts max(plan, event cost),
/// never their sum.
struct CablePacingTests {
    /// Replays a run as the helper's loop does: `costs[i]` is what step i's event took, `waits[i]` its after_ms.
    /// Answers when each step started and when the run ended.
    private func replay(waits: [Double], costs: [Double]) -> (starts: [Double], end: Double) {
        var pacing = CablePacing()
        var clock = 0.0
        var starts: [Double] = []
        for (wait, cost) in zip(waits, costs) {
            starts.append(clock)
            clock += cost
            clock += pacing.sleepMs(after: wait, elapsedMs: clock)
        }
        return (starts, clock)
    }

    @Test func eventsThatCostNothingStartOnThePlan() {
        let run = replay(waits: [16, 24, 24, 0], costs: [0, 0, 0, 0])
        #expect(run.starts == [0, 16, 40, 64])
        #expect(run.end == 64)
    }

    /// The old loop slept every whole wait after each event: 64 + 4 * 10 = 104 ms.
    @Test func cheapEventsKeepThePlansDueTimes() {
        let run = replay(waits: [16, 24, 24, 0], costs: [10, 10, 10, 10])
        #expect(run.starts == [0, 16, 40, 64])
        #expect(run.end == 74)
    }

    @Test func eventsSlowerThanTheirWaitsRunBackToBackWithNoNegativeSleep() {
        let run = replay(waits: [16, 16, 16, 0], costs: [40, 40, 40, 40])
        #expect(run.starts == [0, 40, 80, 120])
        #expect(run.end == 160)
    }

    @Test func aSlowFirstEventIsCaughtUpByTheStepsAfterIt() {
        let run = replay(waits: [16, 24, 24, 24, 0], costs: [70, 5, 5, 5, 5])
        #expect(run.starts == [0, 70, 75, 80, 88])
        #expect(run.end == 93)
    }

    /// A switcher-shaped plan from the pacing measurement (a 16 ms down, 10 moves of 24 ms, 8 holds of 50 ms, the up)
    /// at 31 ms an event lasts its 656 ms plan plus the last event, not 656 + 20 * 31 = 1276 ms.
    @Test func theAppSwitcherPlanLastsItsPlan() {
        let waits = [16.0] + Array(repeating: 24.0, count: 10) + Array(repeating: 50.0, count: 8) + [0]
        let run = replay(waits: waits, costs: Array(repeating: 31, count: 20))
        #expect(run.end == 687)
    }

    @Test func aNegativeWaitIsNone() {
        var pacing = CablePacing()
        #expect(pacing.sleepMs(after: -50, elapsedMs: 0) == 0)
        #expect(pacing.dueMs == 0)
    }

    @Test func barriersFollowTheFingerAndTheHolds() {
        #expect(CablePacing.barrier(phase: 0, isLast: false, waitMs: 0))  // down
        #expect(CablePacing.barrier(phase: 2, isLast: false, waitMs: 0))  // up
        #expect(!CablePacing.barrier(phase: 1, isLast: false, waitMs: 16))  // a move in a flick
        #expect(CablePacing.barrier(phase: 1, isLast: false, waitMs: 50))  // a move before a hold
        #expect(CablePacing.barrier(phase: 1, isLast: true, waitMs: 0))  // a run's last step
    }
}
