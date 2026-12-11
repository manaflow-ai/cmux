import CmuxSurfaceLatency
import Foundation
import Testing

private let ms: UInt64 = 1_000_000
private let base: UInt64 = 10_000 * ms

private func take(_ tracker: inout StreamQualityTracker, at now: UInt64) throws -> SurfaceSummary {
    let summary = tracker.takeSummary(at: now)
    return try #require(summary)
}

@Suite("Stream quality")
struct StreamQualityTrackerTests {
    @Test("start is the request to the first frame, once")
    func startTime() {
        var tracker = StreamQualityTracker(kind: .browser)
        tracker.requested(at: base)
        let first = tracker.frame(at: base + 640 * ms)
        #expect(first.startMs == 640)
        let r1 = tracker.frame(at: base + 700 * ms).startMs
        #expect(r1 == nil)
        // A new request starts the clock again.
        tracker.requested(at: base + 5_000 * ms)
        let r2 = tracker.frame(at: base + 5_100 * ms).startMs
        #expect(r2 == 100)
    }

    @Test("decoded fps is the p50 of seconds that had at least two frames")
    func fpsWindow() throws {
        var tracker = StreamQualityTracker(kind: .simulator)
        tracker.requested(at: base)
        // Seconds with 30, 30 and 60 frames, and one idle second with a single frame.
        var t = base
        for (index, perSecond) in [30, 30, 60, 1, 30].enumerated() {
            let second = base + UInt64(index) * 1_000 * ms
            for frame in 0..<perSecond { t = second + UInt64(frame) * (1_000 * ms / UInt64(perSecond)); tracker.frame(at: t) }
        }
        let summary = try take(&tracker, at: t + ms)
        #expect(summary.counters.decodedFpsP50 == 30)
        #expect(summary.surface == .streamQuality)
        #expect(summary.op == "simulator")
    }

    @Test("a browser page frozen after input counts one freeze of the gap")
    func freezeAfterInput() throws {
        var tracker = StreamQualityTracker(kind: .browser)
        tracker.requested(at: base)
        tracker.frame(at: base + 200 * ms)
        tracker.expectFrames(at: base + 5_000 * ms)
        tracker.frame(at: base + 5_650 * ms)
        let summary = try take(&tracker, at: base + 6_000 * ms)
        #expect(summary.counters.freezeCount == 1)
        #expect(summary.counters.freezeMs == 650)
    }

    @Test("a quick answer to input is not a freeze, and a still page with no input is not frozen")
    func noFreeze() throws {
        var tracker = StreamQualityTracker(kind: .browser)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        tracker.expectFrames(at: base + 1_000 * ms)
        tracker.frame(at: base + 1_250 * ms)
        // Seconds of nothing, no input: the page is still.
        let summary = try take(&tracker, at: base + 60_000 * ms)
        #expect(summary.counters.freezeCount == 0)
        #expect(summary.counters.freezeMs == 0)
    }

    @Test("input that is never answered counts once when the window closes")
    func openFreeze() throws {
        var tracker = StreamQualityTracker(kind: .simulator)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        tracker.expectFrames(at: base + 2_000 * ms)
        let first = try take(&tracker, at: base + 2_500 * ms)
        #expect(first.counters.freezeCount == 1)
        #expect(first.counters.freezeMs == 500)
        // Not counted again by the next window.
        let second = tracker.takeSummary(at: base + 2_600 * ms)
        #expect(second == nil || second?.counters.freezeCount == 0)
    }

    @Test("a stream that is hidden is not frozen")
    func pauseForgetsTheGap() throws {
        var tracker = StreamQualityTracker(kind: .simulator)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        tracker.expectFrames(at: base + 1_000 * ms)
        tracker.pause()
        let summary = try take(&tracker, at: base + 30_000 * ms)
        #expect(summary.counters.freezeCount == 0)
    }

    @Test("a continuous stream freezes on any gap over 300 ms between frames")
    func continuousFreeze() throws {
        var tracker = StreamQualityTracker(kind: .browser, mode: .continuous)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        tracker.frame(at: base + 116 * ms)
        tracker.frame(at: base + 417 * ms)   // 301 ms gap
        tracker.frame(at: base + 700 * ms)   // 283 ms gap: fine
        let summary = try take(&tracker, at: base + 701 * ms)
        #expect(summary.counters.freezeCount == 1)
        #expect(summary.counters.freezeMs == 301)
    }

    @Test("a gap of exactly 300 ms is not a freeze")
    func thresholdIsExclusive() throws {
        var tracker = StreamQualityTracker(kind: .browser, mode: .continuous)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        tracker.frame(at: base + 400 * ms)
        let summary = try take(&tracker, at: base + 401 * ms)
        #expect(summary.counters.freezeCount == 0)
    }

    @Test("decode drops count what is new since the last total")
    func drops() throws {
        var tracker = StreamQualityTracker(kind: .gui)
        tracker.requested(at: base)
        tracker.frame(at: base + 300 * ms)
        tracker.decodeDrops(total: 5)
        tracker.decodeDrops(total: 9)
        tracker.decodeDrops(total: 9)
        let summary = try take(&tracker, at: base + 2_000 * ms)
        #expect(summary.counters.droppedFrames == 4)
    }

    @Test("a polled GUI stream takes fps, drops and freezes from WebRTC's stats")
    func polledStats() throws {
        var tracker = StreamQualityTracker(kind: .gui)
        tracker.requested(at: base)
        let r3 = tracker.frame(at: base + 900 * ms).startMs
        #expect(r3 == 900)
        tracker.stats(at: base + 1_000 * ms, fps: 60, framesDropped: 0, freezeCount: 0, freezeSeconds: 0)
        tracker.stats(at: base + 2_000 * ms, fps: 58, framesDropped: 2, freezeCount: 1, freezeSeconds: 0.4)
        tracker.stats(at: base + 3_000 * ms, fps: 60, framesDropped: 2, freezeCount: 1, freezeSeconds: 0.4)
        let summary = try take(&tracker, at: base + 3_100 * ms)
        #expect(summary.counters.decodedFpsP50 == 60)
        #expect(summary.counters.droppedFrames == 2)
        #expect(summary.counters.freezeCount == 1)
        #expect(summary.counters.freezeMs == 400)
        // No frame arrives between polls, and that is not a freeze.
        #expect(summary.counters.freezeCount == 1)
    }

    @Test("bitrate is sampled at most every five seconds and reported as the p50")
    func bitrate() throws {
        var tracker = StreamQualityTracker(kind: .gui)
        tracker.requested(at: base)
        tracker.frame(at: base + 100 * ms)
        let r4 = tracker.bitrate(kbps: 900, at: base + 1_000 * ms)
        #expect(r4)
        let r5 = tracker.bitrate(kbps: 5_000, at: base + 3_000 * ms)
        #expect(!r5)
        let r6 = tracker.bitrate(kbps: 1_500, at: base + 6_000 * ms)
        #expect(r6)
        let r7 = tracker.bitrate(kbps: 1_200, at: base + 11_000 * ms)
        #expect(r7)
        let summary = try take(&tracker, at: base + 12_000 * ms)
        #expect(summary.counters.bitrateKbpsP50 == 1_200)
    }

    @Test("frame age comes only when the host stamps frames, and once a second")
    func frameAge() {
        var tracker = StreamQualityTracker(kind: .browser)
        tracker.requested(at: base)
        let r8 = tracker.frame(at: base + 100 * ms, hostAgeMicros: 80_000).frameAgeMs
        #expect(r8 == 80)
        let r9 = tracker.frame(at: base + 140 * ms, hostAgeMicros: 90_000).frameAgeMs
        #expect(r9 == nil)
        let r10 = tracker.frame(at: base + 1_200 * ms, hostAgeMicros: 70_000).frameAgeMs
        #expect(r10 == 70)
        // A host that does not stamp frames gives no age at all.
        let r11 = tracker.frame(at: base + 2_300 * ms, hostAgeMicros: nil).frameAgeMs
        #expect(r11 == nil)
    }

    @Test("a window with no frames gives no summary, and a new window starts empty")
    func emptyAndReset() throws {
        var tracker = StreamQualityTracker(kind: .simulator)
        tracker.requested(at: base)
        let r12 = tracker.takeSummary(at: base + 1_000 * ms)
        #expect(r12 == nil)
        tracker.frame(at: base + 100 * ms)
        tracker.frame(at: base + 120 * ms)
        #expect(try take(&tracker, at: base + 200 * ms).counters.freezeCount == 0)
        let r13 = tracker.takeSummary(at: base + 300 * ms)
        #expect(r13 == nil)
    }
}
