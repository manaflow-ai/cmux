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

/// Measures the time the test process was scheduled since it was made, by the rule of
/// `ScheduledTimeClock`: a ticker charges each 20 ms slice at most 100 ms, so a runner stall does
/// not count. A bound on a reattach (`TerminalSelfRecoveryTests.byItself`) then fails on a slow
/// liveness check, not on a stopped runner: ios-fast run 46234294429 read a silent idle reattach
/// at 15 853 ms wall time, over the 15 000 ms bound, where a quiet Mac reads about 2-5 s.
final class ScheduledStopwatch: @unchecked Sendable {
    private let lock = NSLock()
    private var charged = Duration.zero
    private var ticker: Task<Void, Never>?

    /// `onMainActor` ticks on the main actor, so the time counted is the time the main actor
    /// ran: a `@MainActor` state machine (the terminal's liveness check) is timed by the turns it
    /// got, not by the turns the kit's other suites, which share that actor, held it for.
    init(slice: Duration = .milliseconds(20), sliceCharge: Duration = .milliseconds(100), onMainActor: Bool = false) {
        if onMainActor {
            ticker = Task { @MainActor [weak self] in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: slice)
                    let now = ContinuousClock.now
                    guard let self else { return }
                    self.add(min(last.duration(to: now), sliceCharge))
                    last = now
                }
            }
        } else {
            ticker = Task.detached { [weak self] in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: slice)
                    let now = ContinuousClock.now
                    guard let self else { return }
                    self.add(min(last.duration(to: now), sliceCharge))
                    last = now
                }
            }
        }
    }

    deinit { ticker?.cancel() }

    private func add(_ duration: Duration) {
        lock.lock()
        charged += duration
        lock.unlock()
    }

    /// The scheduled time so far.
    var elapsed: Duration {
        lock.lock()
        defer { lock.unlock() }
        return charged
    }
}
