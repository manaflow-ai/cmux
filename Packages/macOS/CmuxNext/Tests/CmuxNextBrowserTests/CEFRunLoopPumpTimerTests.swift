import CoreFoundation
import Testing
@testable import CmuxNextBrowser

/// Sentry (NEXT nightly 2026-12-04): a 2.6 s main-thread hang sampled in `CFRunLoopTimerSetNextFireDate`'s
/// common-mode lookup, from `CEFRunLoopPumpTimer.disarm()` re-parking a timer that was already parked on
/// each CEF request with nothing to wake for. A parked timer stays as it is.
@MainActor
@Suite struct CEFRunLoopPumpTimerTests {
    @Test func disarmingAParkedTimerWritesNoFireDate() {
        let timer = CEFRunLoopPumpTimer()
        defer { timer.invalidate() }
        #expect(timer.isParked, "a new timer starts parked")
        timer.disarm()
        timer.disarm()
        #expect(timer.fireDateWrites == 0)
    }

    @Test func onlyTheFirstDisarmAfterAnArmWrites() {
        let timer = CEFRunLoopPumpTimer()
        defer { timer.invalidate() }
        timer.arm(after: 60, tolerance: 0.001)
        #expect(!timer.isParked)
        #expect(timer.fireDateWrites == 1)
        for _ in 0..<5 { timer.disarm() }
        #expect(timer.isParked)
        #expect(timer.fireDateWrites == 2, "one park, then nothing")
        timer.arm(after: 60, tolerance: 0.001)
        timer.arm(after: 30, tolerance: 0.001)
        #expect(timer.fireDateWrites == 4, "every arm still moves the fire date")
    }

    @Test func aFireParksTheTimerSoTheNextDisarmWritesNothing() async {
        let timer = CEFRunLoopPumpTimer()
        defer { timer.invalidate() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            timer.onFire = { done.resume() }
            timer.arm(after: 0, tolerance: 0)
        }
        #expect(timer.isParked)
        let writes = timer.fireDateWrites
        timer.disarm()
        #expect(timer.fireDateWrites == writes)
    }
}
