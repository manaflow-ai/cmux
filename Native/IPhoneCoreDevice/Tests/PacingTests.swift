// Tests of the helper's step pacing (Helper/Pacing.swift), built with it by Tests/run.sh: no XCTest, no CoreDevice.
// Exits 1 on the first failed expectation, naming it.

import Darwin

func expect(_ condition: Bool, _ name: String) {
    guard condition else {
        print("FAIL: \(name)")
        exit(1)
    }
    print("ok: \(name)")
}

/// Replays a run: `costs[i]` is what step i's event took, `waits[i]` its after_ms. Answers when each step started
/// and when the run ended, as the helper's loop computes them.
func replay(waits: [Double], costs: [Double]) -> (starts: [Double], end: Double) {
    var pacing = Pacing()
    var clock = 0.0
    var starts: [Double] = []
    for (wait, cost) in zip(waits, costs) {
        starts.append(clock)
        clock += cost
        clock += pacing.sleepMs(after: wait, elapsedMs: clock)
    }
    return (starts, clock)
}

// Events that cost nothing start exactly on the plan.
let noCost = replay(waits: [16, 24, 24, 0], costs: [0, 0, 0, 0])
expect(noCost.starts == [0, 16, 40, 64] && noCost.end == 64, "free events start on the plan")

// Cheap events: the run lasts the plan, not plan plus cost (the old loop slept every whole wait: 64 + 4 * 10 = 104).
let cheap = replay(waits: [16, 24, 24, 0], costs: [10, 10, 10, 10])
expect(cheap.starts == [0, 16, 40, 64] && cheap.end == 74, "cheap events keep the plan's due times")

// Events slower than their waits: no sleep at all, never a negative one; the run lasts the events' cost.
let slow = replay(waits: [16, 16, 16, 0], costs: [40, 40, 40, 40])
expect(slow.starts == [0, 40, 80, 120] && slow.end == 160, "slow events run back to back")

// A slow first event (the session's first send) is caught up by the steps after it.
let slowFirst = replay(waits: [16, 24, 24, 24, 0], costs: [70, 5, 5, 5, 5])
expect(slowFirst.starts == [0, 70, 75, 80, 88] && slowFirst.end == 93, "a slow first event is caught up")

// The 20-step app-switcher plan (16 ms, 10 moves of 24 ms, 8 holds of 50 ms) at 31 ms per event lasts about its
// plan: 656 ms planned, 620 ms of events, so about 656 ms plus the last event, not 1276 ms.
let switcherWaits = [16.0] + Array(repeating: 24.0, count: 10) + Array(repeating: 50.0, count: 8) + [0]
let switcher = replay(waits: switcherWaits, costs: Array(repeating: 31, count: 20))
expect(switcher.end < 700 && switcher.end >= 656, "the app-switcher plan lasts its plan")

// Negative waits count as none.
var pacing = Pacing()
expect(pacing.sleepMs(after: -50, elapsedMs: 0) == 0 && pacing.dueMs == 0, "a negative wait is none")

// Barriers: always on down and up and on a run's last step; a move only before a hold.
expect(Pacing.barrier(phase: 0, isLast: false, waitMs: 0), "down sends a barrier")
expect(Pacing.barrier(phase: 2, isLast: false, waitMs: 0), "up sends a barrier")
expect(!Pacing.barrier(phase: 1, isLast: false, waitMs: 16), "a move in a flick sends none")
expect(Pacing.barrier(phase: 1, isLast: false, waitMs: 50), "a move before a hold sends one")
expect(Pacing.barrier(phase: 1, isLast: true, waitMs: 0), "a run's last move sends one")
print("PacingTests: all passed")
