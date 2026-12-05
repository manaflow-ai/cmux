@testable import CmuxNextDesign
import Foundation
import Testing

/// `perf.input_latency` and `perf.drive.scroll`'s arithmetic, without a display (goal chats-flat-at-any-length).
@Suite struct PerfInputLatencyLogTests {
    @Test func aKeyLandsOnTheFirstFrameAfterItsTurnEnded() {
        var log = InputLatencyLog()
        log.key(eventTime: 10.000)
        // A frame before the key's turn ended does not carry it.
        log.frame(callbackAt: 10.002, target: 10.008, refresh: 1.0 / 120)
        #expect(log.pending.count == 1)
        log.turnEnded(at: 10.004)
        log.frame(callbackAt: 10.010, target: 10.0163, refresh: 1.0 / 120)
        #expect(log.pending.isEmpty)
        #expect(abs(log.dispatchMs[0] - 4) < 0.001)
        #expect(abs(log.frameMs[0] - 16.3) < 0.001)
    }

    @Test func aTurnEndsOnlyTheKeysSeenBeforeIt() {
        var log = InputLatencyLog()
        log.key(eventTime: 1.0)
        log.turnEnded(at: 1.001)
        log.key(eventTime: 1.002)
        log.frame(callbackAt: 1.003, target: 1.008, refresh: nil)
        #expect(log.frameMs.count == 1)
        #expect(log.pending.count == 1)
        #expect(log.pending[0].dispatched == nil)
    }

    @Test func theReportCountsSlowKeysAgainstTheRefresh() {
        var log = InputLatencyLog()
        for index in 0..<10 {
            let t = Double(index)
            log.key(eventTime: t)
            log.turnEnded(at: t + (index == 9 ? 0.020 : 0.002))
            log.frame(callbackAt: t + 0.021, target: t + (index == 9 ? 0.060 : 0.008), refresh: 1.0 / 120)
        }
        let report = log.report
        #expect(report["keys"] as? Int == 10)
        #expect(report["frame_over_50_ms"] as? Int == 1)
        #expect(report["dispatch_over_refresh"] as? Int == 1)
        #expect(abs((report["frame_max_ms"] as? Double ?? 0) - 60) < 0.001)
    }

    @Test func scrollStepsSumToSpeedTimesTime() {
        var steps = ScrollDriveSteps(pxPerSecond: -1_234, seconds: 1)
        var total = 0
        var frames = 0
        while !steps.isDone {
            total += Int(steps.advance(by: 1.0 / 120))
            frames += 1
        }
        #expect(frames == 120)
        #expect(total == -1_234)
        #expect(steps.advance(by: 1.0 / 120) == 0)
    }
}
