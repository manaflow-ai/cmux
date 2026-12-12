@testable import CmuxTabsKit
import Testing

struct ZoomFrameLogTests {
    @Test func countsLongFramesFromTheTap() {
        var log = ZoomFrameLog()
        log.begin(at: 10, toOverview: true)
        // Tap to first frame 30 ms (a hitch), then 120 Hz frames, one missed.
        var t = 10.030
        log.frame(at: t)
        for i in 0..<20 {
            t += i == 7 ? 2.0 / 120 : 1.0 / 120
            log.frame(at: t)
        }
        let summary = log.end(maxFPS: 120)
        let s = try! #require(summary)
        #expect(s.toOverview && s.frames == 21)
        #expect(abs(s.firstFrameMs - 30) < 0.01 && abs(s.worstMs - 30) < 0.01)
        #expect(s.over8ms == 2 && s.over16ms == 1)
        // The leading intervals, for a zoom that starts at half rate.
        #expect(s.firstMs.count == ZoomFrameLog.leading)
        #expect(s.firstMs.first == 30 && s.firstMs[1] == 8.3)
        let again = log.end(maxFPS: 120)
        #expect(!log.isRunning && again == nil)
    }

    /// The frames held still before the zoom moves (`ZoomStartHold`) count toward its start, not
    /// its motion: a held start then frames at the display's rate is one motion.
    @Test func separatesTheHeldStartFromTheMotion() {
        var log = ZoomFrameLog()
        log.begin(at: 0, toOverview: false)
        var t = 0.0
        for step in [0.040, 0.033, 0.033] { t += step; log.frame(at: t) }   // held
        t += 1.0 / 120; log.frame(at: t); log.moved()                        // the first moving frame
        log.moved()                                                          // once only
        for _ in 0..<30 { t += 1.0 / 120; log.frame(at: t) }
        let summary = log.end(maxFPS: 120)
        let s = try! #require(summary)
        #expect(abs(s.startMs - (40 + 33 + 33 + 1000.0 / 120)) < 0.01)
        #expect(s.motionOver16ms == 0 && s.motionWorstMs < 8.4)
        #expect(s.over16ms == 3)
    }
}
