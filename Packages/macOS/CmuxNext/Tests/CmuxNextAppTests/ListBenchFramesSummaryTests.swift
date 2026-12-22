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
}
#endif
