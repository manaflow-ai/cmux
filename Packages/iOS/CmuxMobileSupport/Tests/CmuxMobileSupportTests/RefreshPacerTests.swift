import Foundation
import Testing
@testable import CmuxMobileSupport

/// Aziz, 2026-12-04: "all swipe to refreshes should have some debouncing so that there's some haptic
/// involved. so that the user gets the feeling that something was attempted". A reload that answered at
/// once ended its refresh the frame it started. ``RefreshPacer`` holds every refresh for its minimum,
/// never lengthens a slow one, and folds a pull that comes while one runs into it.
@MainActor
@Suite struct RefreshPacerTests {
    /// A clock that moves only when the test advances it.
    final class ManualClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }

        private struct Sleeper {
            let deadline: Instant
            let continuation: CheckedContinuation<Void, any Error>
        }

        private let lock = NSLock()
        private var instant = Instant(offset: .zero)
        private var sleepers: [Sleeper] = []
        private var sleeps = 0

        var now: Instant { lock.withLock { instant } }
        var minimumResolution: Duration { .zero }
        /// How many sleeps were asked for (one that returned at once counts too).
        var sleepCount: Int { lock.withLock { sleeps } }
        var isSleeping: Bool { lock.withLock { !sleepers.isEmpty } }

        func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let now = lock.withLock {
                    sleeps += 1
                    if deadline <= instant { return true }
                    sleepers.append(Sleeper(deadline: deadline, continuation: continuation))
                    return false
                }
                if now { continuation.resume() }
            }
        }

        /// Moves time on and wakes every sleeper whose deadline passed.
        func advance(by duration: Duration) {
            let due = lock.withLock {
                instant = instant.advanced(by: duration)
                let due = sleepers.filter { $0.deadline <= instant }
                sleepers.removeAll { $0.deadline <= instant }
                return due
            }
            for sleeper in due { sleeper.continuation.resume() }
        }
    }

    /// Work the test finishes by hand, after advancing the clock.
    @MainActor
    final class Gate {
        private(set) var started = 0
        private var continuation: CheckedContinuation<Void, Never>?

        func run() async {
            started += 1
            await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// What the refreshes did, read by the test between steps.
    @MainActor
    final class Log {
        var loads = 0
        var ended = false
        var secondEnded = false
    }

    /// Yields to other tasks until `done`, a bounded number of times.
    private func settle(until done: () -> Bool) async {
        for _ in 0 ..< 1_000 where !done() { await Task.yield() }
    }

    /// Mail's arm-to-close, measured on Aziz's recording of 2026-12-05: 0.90 and 0.93 s.
    @Test func theMinimumIsMailsArmToClose() {
        #expect(RefreshPacer.minimumVisible >= .milliseconds(850))
        #expect(RefreshPacer.minimumVisible <= .milliseconds(950))
    }

    /// A reload that answers at once still refreshes for the whole minimum.
    @Test func instantWorkStillShowsForTheMinimum() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let log = Log()
        let refresh = Task { @MainActor in
            await pacer.run { log.loads += 1 }
            log.ended = true
        }
        await settle { clock.isSleeping }
        #expect(log.loads == 1)
        #expect(pacer.isRunning)
        #expect(!log.ended, "an instant reload ended the refresh at once")
        clock.advance(by: .milliseconds(699))
        await settle { log.ended }
        #expect(!log.ended, "the refresh ended before its minimum")
        clock.advance(by: .milliseconds(1))
        await refresh.value
        #expect(log.ended)
        #expect(!pacer.isRunning)
    }

    /// Work part way through the minimum: the refresh ends at the minimum, measured from its start.
    @Test func workShorterThanTheMinimumEndsAtTheMinimum() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let gate = Gate()
        let log = Log()
        let refresh = Task { @MainActor in
            await pacer.run { await gate.run() }
            log.ended = true
        }
        await settle { gate.started == 1 }
        clock.advance(by: .milliseconds(300))
        gate.finish()
        await settle { clock.isSleeping }
        #expect(!log.ended)
        clock.advance(by: .milliseconds(399))
        await settle { log.ended }
        #expect(!log.ended, "the refresh ended 1 ms before its minimum")
        clock.advance(by: .milliseconds(1))
        await refresh.value
        #expect(log.ended)
    }

    /// Work slower than the minimum is not made longer: the refresh ends with the work, no sleep.
    @Test func slowWorkIsNotExtended() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let gate = Gate()
        let log = Log()
        let refresh = Task { @MainActor in
            await pacer.run { await gate.run() }
            log.ended = true
        }
        await settle { gate.started == 1 }
        clock.advance(by: .milliseconds(2_500))
        gate.finish()
        await refresh.value
        #expect(log.ended)
        #expect(clock.sleepCount == 0, "a slow refresh waited again after its work")
        #expect(!clock.isSleeping)
    }

    /// Work that ends exactly at the minimum waits no longer.
    @Test func workEndingAtTheMinimumWaitsNoLonger() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let gate = Gate()
        let refresh = Task { @MainActor in await pacer.run { await gate.run() } }
        await settle { gate.started == 1 }
        clock.advance(by: .milliseconds(700))
        gate.finish()
        await refresh.value
        #expect(!clock.isSleeping)
    }

    /// A second pull while a refresh runs starts no second load; it ends when the first refresh ends.
    @Test func aSecondPullWhileOneRunsIsCoalesced() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let gate = Gate()
        let log = Log()
        let first = Task { @MainActor in
            await pacer.run {
                log.loads += 1
                await gate.run()
            }
            log.ended = true
        }
        await settle { gate.started == 1 }
        let second = Task { @MainActor in
            await pacer.run { log.loads += 1 }
            log.secondEnded = true
        }
        await settle { false }
        #expect(log.loads == 1, "the second pull started a second load")
        #expect(!log.secondEnded, "the second pull ended before the running refresh")
        clock.advance(by: .milliseconds(200))
        gate.finish()
        await settle { clock.isSleeping }
        #expect(!log.ended)
        #expect(!log.secondEnded)
        clock.advance(by: .milliseconds(500))
        await first.value
        await second.value
        #expect(log.ended)
        #expect(log.secondEnded)
        #expect(log.loads == 1)
    }

    /// Once a refresh ended, the next pull loads again and gets its own minimum.
    @Test func aPullAfterTheRefreshEndedLoadsAgain() async {
        let clock = ManualClock()
        let pacer = RefreshPacer(minimum: .milliseconds(700), clock: clock)
        let log = Log()
        let first = Task { @MainActor in await pacer.run { log.loads += 1 } }
        await settle { clock.isSleeping }
        clock.advance(by: .milliseconds(700))
        await first.value
        let second = Task { @MainActor in
            await pacer.run { log.loads += 1 }
            log.ended = true
        }
        await settle { clock.isSleeping }
        #expect(log.loads == 2)
        #expect(!log.ended, "the second refresh skipped its minimum")
        clock.advance(by: .milliseconds(700))
        await second.value
        #expect(log.ended)
    }

    /// The real clock: an instant reload takes the minimum in wall time, and not much more.
    @Test func theDefaultClockHoldsAnInstantReload() async {
        let pacer = RefreshPacer(minimum: .milliseconds(150))
        let start = ContinuousClock.now
        await pacer.run {}
        let took = start.duration(to: .now)
        #expect(took >= .milliseconds(150))
        #expect(took < .seconds(2))
    }
}
