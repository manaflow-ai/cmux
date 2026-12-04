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
}
