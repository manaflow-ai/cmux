@testable import CmuxNextControl
import CmuxNextWakeups
import Foundation
import Testing

/// An idle app that some timer wakes keeps the busy watchdog watching, one window close (a sampling-queue
/// wake) per window. After a calm window (every share under a tenth of its threshold) the next window is
/// ``BusyWatchdog/calmWindowFactor`` times longer: the shares are per wall second, so a longer window reads
/// a busy spin the same (plans/cmux-next/idle-wakeups.md).
@Suite struct BusyWatchdogCalmTests {
    private let watchdog = BusyWatchdog(configuration: .init(window: .seconds(10), mainThreadThreshold: 0.3,
                                                             processThreshold: 0.5, helperThreshold: 0.5, logBusy: false),
                                        log: HangLog(), ledger: WakeupLedger(), activity: ExpectedActivity())

    @Test func aCalmWindowLengthensTheNext() {
        let idle = BusyWatchdog.WindowShares(main: 0.001, process: 0.004, helper: 0.002)
        #expect(watchdog.nextWindowLength(after: idle) == .seconds(10) * BusyWatchdog.calmWindowFactor)
        #expect(BusyWatchdog.calmWindowFactor > 1)
    }

    @Test func aWindowNearAThresholdKeepsTheBaseLength() {
        #expect(watchdog.nextWindowLength(after: .init(main: 0.05, process: 0.004, helper: 0)) == .seconds(10))
        #expect(watchdog.nextWindowLength(after: .init(main: 0, process: 0.06, helper: 0)) == .seconds(10))
        #expect(watchdog.nextWindowLength(after: .init(main: 0, process: 0, helper: 0.06)) == .seconds(10))
    }

    /// Input, an animation or output during the window: the person is there, so watch at the base length.
    @Test func aWindowWithActivityKeepsTheBaseLength() {
        #expect(watchdog.nextWindowLength(after: nil) == .seconds(10))
    }

    /// The whole watchdog: an app that stays awake but calm takes a few long windows, not one every base length.
    @Test func calmWindowsTakeFewerDeadlines() async throws {
        let ledger = WakeupLedger()
        // Out-of-reach thresholds: every window is calm.
        let watchdog = BusyWatchdog(configuration: .init(window: .milliseconds(100), mainThreadThreshold: 100,
                                                         processThreshold: 100, helperThreshold: 100, logBusy: false),
                                    log: HangLog(), ledger: ledger, activity: ExpectedActivity())
        // Awake for 1.2 s: base-length windows would take about 12 deadlines; calm ones 100 ms, then 300 ms each.
        let end = ContinuousClock.now + .milliseconds(1_200)
        while ContinuousClock.now < end {
            watchdog.noteAwake()
            try await Task.sleep(for: .milliseconds(20))
        }
        let deadlines = ledger.snapshot().first { $0.owner == "BusyWatchdog.window" }?.count ?? 0
        #expect(deadlines >= 1)
        #expect(deadlines <= 7, "window deadlines: \(deadlines)")
    }
}
