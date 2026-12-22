#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalListCore
@testable import CmuxNextSidebar
import Testing

/// The bench record carries the main thread's whole time over a phase and its frames over 16 ms, beside the
/// percentiles: a change done in one heavy frame and the same work spread over two have different p95s and the same
/// total (n5000 pin, r17 on cmux19: Metal CPU p95 42 ms against 32, with fewer frames over 16 ms and a lower p99).
@MainActor
struct ListBenchFramesSummaryTests {
    @Test func aRecordCarriesTheMainThreadsTotalAndItsHeavyFrames() {
        var summary = ListBenchFrames.Summary()
        summary.cpuTotalMs = 412.5
        summary.cpuOver16 = 7
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n5000", appearance: "light", phase: "pin")
        record.take(summary)
        #expect(record.counters["mainCpuTotalMs"] == 412.5)
        #expect(record.counters["mainCpuOver16"] == 7)
    }

    /// Each timed action's frame and the frames after it, averaged over the actions: one heavy frame per action reads
    /// as a high offset 0 and a quiet offset 1; the same work spread over two frames reads as two moderate ones.
    @Test func aRecordCarriesTheFramesAfterEachAction() {
        // Two actions, in frames 1 and 4: 30 then 10 ms after the first, 20 then 0 after the second; the first's
        // fourth frame is the second's own, and the second has no fourth frame.
        let cpu = [1.0, 30, 10, 2, 20, 0, 1]
        let after = ListBenchFrames.afterActions(cpu, [1, 4], frames: 4)
        #expect(after == [25, 5, 1.5, 20], "\(after)")
        #expect(ListBenchFrames.afterActions(cpu, [6], frames: 3) == [1, 0, 0], "an action at the end has no later frames")
        #expect(ListBenchFrames.afterActions(cpu, [], frames: 3).isEmpty)

        var summary = ListBenchFrames.Summary()
        summary.actionCpu = after
        summary.actionCpuMax = 30
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n5000", appearance: "light", phase: "pin")
        record.take(summary)
        #expect(record.counters["actionCpu0"] == 25)
        #expect(record.counters["actionCpu1"] == 5)
        #expect(record.counters["actionCpu3"] == 20)
        #expect(record.counters["actionCpuMax"] == 30)
        var none = ListBenchRecord(platform: "mac", renderer: "old", fixture: "n50", appearance: "dark", phase: "fling")
        none.take(ListBenchFrames.Summary())
        #expect(none.counters["actionCpu0"] == nil, "a phase with no timed actions writes no action frames")
    }
}
#endif
