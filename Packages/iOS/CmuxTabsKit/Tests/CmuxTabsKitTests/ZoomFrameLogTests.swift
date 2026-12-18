@testable import CmuxTabsKit
import Testing

struct ZoomFrameLogTests {
    /// A callback that carries a frame from before the tap is no frame of the zoom (2026-12-14:
    /// a card tap logged a first frame of 0 ms and a second of 421 ms for a real wait of 136 ms).
    @Test func aFrameFromBeforeTheTapIsNotLogged() throws {
        var log = ZoomFrameLog()
        log.begin(at: 10, toOverview: false)
        log.frame(at: 10 - 0.285)
        log.frame(at: 10.136)
        log.moved()
        log.frame(at: 10.136 + 1.0 / 60)
        // `end` is mutating: called outside `#require`, whose expansion takes the value immutably.
        let ended = log.end(maxFPS: 60)
        let summary = try #require(ended)
        #expect(summary.frames == 2)
        #expect(abs(summary.firstFrameMs - 136) < 0.01)
        #expect(abs(summary.startMs - 136) < 0.01)
        #expect(summary.motionOver16ms == 0)
    }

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
