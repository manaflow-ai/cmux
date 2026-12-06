@testable import CmuxNextControl
import Testing

/// The starvation probe checks every interval only while the host could starve the main thread: on a calm
/// host (one-minute load at most half the cores) it waits three intervals, so an idle app on an idle Mac stops
/// waking for it every 5 s (0.16 of the app's 1.4 wakeups/s on cmux20-bench, 2026-12-03).
struct StarvationProbeDelayTests {
    private let interval = Duration.seconds(5)

    @Test func aCalmHostWaitsThreeIntervals() {
        let calm = HostLoad(one: 2.5, five: 3, fifteen: 3, cores: 10)
        #expect(MainThreadWatchdog.nextProbeDelay(interval: interval, host: calm) == .seconds(15))
        let halfTheCores = HostLoad(one: 5, five: 5, fifteen: 5, cores: 10)
        #expect(MainThreadWatchdog.nextProbeDelay(interval: interval, host: halfTheCores) == .seconds(15))
    }

    @Test func aBusyOrOverloadedHostKeepsTheInterval() {
        let busy = HostLoad(one: 5.1, five: 4, fifteen: 3, cores: 10)
        #expect(MainThreadWatchdog.nextProbeDelay(interval: interval, host: busy) == interval)
        let overloaded = HostLoad(one: 205, five: 172, fifteen: 144, cores: 10)
        #expect(MainThreadWatchdog.nextProbeDelay(interval: interval, host: overloaded) == interval)
    }

    @Test func anUnreadLoadKeepsTheInterval() {
        #expect(MainThreadWatchdog.nextProbeDelay(interval: interval, host: nil) == interval)
    }

    /// A calm host's check may run on any wake in the second half of its wait, so at idle it rides the app's other
    /// wakes instead of taking one of its own: with a 2.5 s window it still fired on its own about every 18 s
    /// (0.055 of the app's wakes a second on the cmux20-bench ledger, 2026-12-05).
    @Test func aCalmCheckRidesAnyWakeInTheSecondHalfOfItsWait() {
        let calm = HostLoad(one: 2.5, five: 3, fifteen: 3, cores: 10)
        let wait = MainThreadWatchdog.nextProbeDelay(interval: interval, host: calm)
        #expect(MainThreadWatchdog.probeEarly >= wait / 2)
        #expect(MainThreadWatchdog.probeEarly < wait)
    }
}
