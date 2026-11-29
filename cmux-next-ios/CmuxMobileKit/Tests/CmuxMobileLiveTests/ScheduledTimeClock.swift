import Foundation

/// A clock for a test's timeout on a fake link: a sleep counts only the time the test was
/// scheduled, not the time the test process was stopped or its actor was busy with other suites.
///
/// A fake link answers in microseconds, so a wait on it times out only when it never comes, or
/// when the runner stopped the test. ios-fast run 46229866173 failed `AcpmuxListPagesTests` on
/// `waitUntilReady` after 30 s, and run 46222499828 logged nothing on any thread for 9 s. Both
/// were changes that did not touch the hub. Each slice of a sleep is charged at most
/// `sliceCharge`, so a stall does not use up the wait. `ceiling` bounds the wall time, under the
/// 60 s test time limit, so a link that never answers still fails within that limit.
/// The same rule as `LinkParkTests.eventually`.
struct ScheduledTimeClock: Clock {
    typealias Instant = ContinuousClock.Instant

    var slice: Duration = .milliseconds(20)
    var sliceCharge: Duration = .milliseconds(100)
    var ceiling: Duration = .seconds(50)

    var now: Instant { ContinuousClock.now }
    var minimumResolution: Duration { ContinuousClock().minimumResolution }

    func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        let start = ContinuousClock.now
        let budget = start.duration(to: deadline)
        var last = start
        var charged = Duration.zero
        while charged < budget, start.duration(to: .now) < ceiling {
            try await Task.sleep(for: min(slice, budget - charged))
            let now = ContinuousClock.now
            charged += min(last.duration(to: now), sliceCharge)
            last = now
        }
    }
}
