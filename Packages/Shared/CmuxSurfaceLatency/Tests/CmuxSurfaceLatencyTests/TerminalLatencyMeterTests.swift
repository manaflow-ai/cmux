import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
import Testing

@Suite("Terminal latency meter")
struct TerminalLatencyMeterTests {
    private func samples(_ rig: Rig, _ surface: LatencySurface) -> [FakeSink.Sample] {
        rig.sink.samples.filter { $0.surface == surface }
    }

    /// The windows that carry the terminal's counters (the meter's flush), not its durations.
    private func counters(_ rig: Rig) -> [TelemetryRecord] {
        rig.sink.windows(.terminalEcho).filter { $0.number("input_count") != nil }
    }

    @Test("a key and the output after it give the echo")
    func match() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 37)
        meter.outputArrived(bytes: 12)
        let echo = samples(rig, .terminalEcho)
        #expect(echo.count == 1)
        #expect(echo.first?.ms == 37)
        #expect(echo.first?.op == "keystroke")
        #expect(echo.first?.outcome == .ok)
        #expect(echo.first?.context.transport == .webrtc)
    }

    @Test("output with no key typed is not an echo")
    func outputWithoutInput() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.outputArrived(bytes: 100)
        meter.framePresented()
        #expect(rig.sink.samples.isEmpty)
    }

    @Test("a key with no output at all is a timeout in the counters, not a sample")
    func noOutput() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 5_000)
        meter.flush()
        #expect(rig.sink.samples.filter { $0.outcome == .ok }.isEmpty)
        #expect(counters(rig).count == 1)
        #expect(counters(rig).first?.number("timeout_count") == 1)
        #expect(counters(rig).first?.number("input_count") == 1)
    }

    @Test("output later than the bound is not matched to the key")
    func boundExceeded() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 1_001)
        meter.outputArrived(bytes: 10)
        #expect(rig.sink.samples.isEmpty)
        meter.flush()
        #expect(counters(rig).first?.number("timeout_count") == 1)
    }

    @Test("output exactly at the bound still matches")
    func atTheBound() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 1_000)
        meter.outputArrived(bytes: 10)
        #expect(samples(rig, .terminalEcho).count == 1)
    }

    @Test("overlapping keys are one sample: the oldest waiting key")
    func overlappingKeys() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 20)
        meter.keyTyped()
        rig.clock.advance(ms: 20)
        meter.keyTyped()
        rig.clock.advance(ms: 10)
        meter.outputArrived(bytes: 3)
        meter.outputArrived(bytes: 3)
        let echo = samples(rig, .terminalEcho)
        #expect(echo.count == 1)
        #expect(echo.first?.ms == 50)
        meter.flush()
        #expect(counters(rig).first?.number("input_count") == 3)
        #expect(counters(rig).first?.number("output_count") == 2)
        #expect((counters(rig).first?.number("timeout_count") ?? 0) == 0)
    }

    @Test("a key typed after the bound passed starts a new wait and counts the old one as lost")
    func staleKeyIsReplaced() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 2_000)
        meter.keyTyped()
        rig.clock.advance(ms: 15)
        meter.outputArrived(bytes: 1)
        #expect(samples(rig, .terminalEcho).first?.ms == 15)
        meter.flush()
        #expect(counters(rig).first?.number("timeout_count") == 1)
    }

    @Test("visible is the key to the frame presented after the echo's batch was parsed")
    func visible() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 30)
        meter.outputArrived(bytes: 4)
        rig.clock.advance(ms: 8)
        let began = meter.batchBegan()
        rig.clock.advance(ms: 2)
        meter.batchParsed(since: began)
        rig.clock.advance(ms: 6)
        meter.framePresented()
        let visible = samples(rig, .terminalVisible)
        #expect(visible.count == 1)
        #expect(visible.first?.ms == 46)
        // The next frame is not the echo's again.
        meter.framePresented()
        #expect(samples(rig, .terminalVisible).count == 1)
    }

    @Test("a frame before the echo's batch was parsed does not show the echo")
    func frameBeforeParse() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 30)
        meter.outputArrived(bytes: 4)
        meter.framePresented()
        #expect(samples(rig, .terminalVisible).isEmpty)
    }

    @Test("a batch that began before the echo arrived is not the echo's")
    func earlierBatchIsNotTheEchos() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        let earlier = meter.batchBegan()
        rig.clock.advance(ms: 5)
        meter.keyTyped()
        rig.clock.advance(ms: 30)
        meter.outputArrived(bytes: 4)
        meter.batchParsed(since: earlier)
        meter.framePresented()
        #expect(samples(rig, .terminalVisible).isEmpty)
    }

    @Test("render is timed for one batch in four")
    func renderSampled() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        for _ in 0..<16 {
            let began = meter.batchBegan()
            rig.clock.advance(ms: 3)
            meter.batchParsed(since: began)
        }
        let render = samples(rig, .terminalRender)
        #expect(render.count == 4)
        #expect(render.allSatisfy { $0.ms == 3 })
    }

    @Test("queue depth and dropped bytes go out with the counters, then start again")
    func countersFlush() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.queueDepth(bytes: 1_000)
        meter.queueDepth(bytes: 9_000)
        meter.queueDepth(bytes: 4_000)
        meter.dropped(bytes: 300)
        meter.dropped(bytes: 200)
        meter.outputArrived(bytes: 10)
        meter.flush()
        let summary = counters(rig).first
        #expect(summary?.number("max_queue_bytes") == 9_000)
        #expect(summary?.number("dropped_bytes") == 500)
        meter.flush()
        #expect(counters(rig).count == 1)
    }

    @Test("counters go out by themselves once a minute, from an output")
    func lazyFlush() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.outputArrived(bytes: 1)
        rig.clock.advance(ms: 61_000)
        meter.outputArrived(bytes: 1)
        #expect(counters(rig).count == 1)
        #expect(counters(rig).first?.number("output_count") == 2)
    }

    @Test("a key typed in the foreground and answered after a suspension is dropped")
    func suspensionDrops() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: rig.reporter)
        meter.keyTyped()
        rig.clock.advance(ms: 300)
        rig.goBackground()
        rig.clock.advance(ms: 400)
        rig.comeToFront()
        rig.clock.advance(ms: 100)
        meter.outputArrived(bytes: 1)
        #expect(rig.sink.samples.isEmpty)
        #expect(rig.sink.recorder.droppedSuspendedCount == 1)
    }

    @Test("a key is a counter bump: it never calls the sink and costs well under a microsecond or two")
    func hotPathIsCheap() {
        let rig = Rig()
        let meter = TerminalLatencyMeter(reporter: SurfaceLatencyReporter(recorder: rig.sink.recorder))
        let keys = 200_000
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<keys { meter.keyTyped() }
        let perKey = Double(DispatchTime.now().uptimeNanoseconds - start) / Double(keys)
        // Loose on purpose (a loaded CI Mac): a clock read, a lock and a few stores are tens of
        // nanoseconds; an allocation or a log line would be microseconds.
        #expect(perKey < 2_000, "per key: \(perKey) ns")
        #expect(rig.sink.samples.isEmpty)
    }
}
