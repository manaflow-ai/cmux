@testable import CmuxNextControl
import CmuxNextCompat
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Testing

/// The starvation probe at idle: a calm host's check (every 15 s) rides the main thread's other wakes instead of
/// waking the app on its own. With a 2.5 s window it still fired on its own about every 18 s (0.055 of the app's
/// wakes a second on the cmux20-bench ledger, 2026-12-05), while the main thread woke for others about twice a second.
@Suite(.timeLimit(.minutes(1)))
struct StarvationProbeRideTests {
    @Test func aCalmCheckRidesAWakeInTheSecondHalfOfItsWait() async throws {
        let clock = ManualClock()
        let coalescer = WakeCoalescerTests.coalescer(clock)
        let ledger = WakeupLedger()
        let timer = MainThreadWatchdog.makeProbeTimer(clock: clock, ledger: ledger, coalescer: coalescer)
        let calm = HostLoad(one: 2.5, five: 3, fifteen: 3, cores: 10)
        let wait = MainThreadWatchdog.nextProbeDelay(interval: .seconds(5), host: calm)
        let (ran, run) = AsyncStream<Void>.makeStream()
        timer.schedule(after: wait) { run.yield() }
        try await clock.waitForSleeper()

        // Another wake 8 s into the 15 s wait: past its half.
        clock.advance(by: .seconds(8))
        coalescer.wake()
        #expect(!timer.isScheduled, "a wake in the second half of a calm wait runs the check")
        if !timer.isScheduled {
            for await _ in ran { break }
        }
        #expect(WakeCoalescerTests.reasons(ledger, "MainThreadWatchdog.starvationProbe") == ["coalesced": 1],
                "it rode the wake: no deadline wake of its own")
    }

    @Test func aBusyHostsCheckKeepsItsOwnDeadline() async throws {
        let clock = ManualClock()
        let coalescer = WakeCoalescerTests.coalescer(clock)
        let ledger = WakeupLedger()
        let timer = MainThreadWatchdog.makeProbeTimer(clock: clock, ledger: ledger, coalescer: coalescer)
        let busy = HostLoad(one: 6, five: 5, fifteen: 4, cores: 10)
        timer.schedule(after: MainThreadWatchdog.nextProbeDelay(interval: .seconds(5), host: busy)) {}
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(1))
        coalescer.wake()
        #expect(timer.isScheduled, "1 s into a busy host's 5 s wait the check still waits")
        timer.cancel()
    }
}
