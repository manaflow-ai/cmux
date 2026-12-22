#if os(iOS) && DEBUG
@testable import CmuxMobileShell
import Testing

@Suite struct ListBenchFrameStepsTests {
    /// The p95 frame is the one `ListBenchFrameStats` reports as the p95, and it carries the steps that ran in it.
    @Test func theP95FrameIsTheOneThePercentileNames() {
        var cpu = Array(repeating: 0.2, count: 100)
        var steps = Array(repeating: [String: Double](), count: 100)
        for (index, ms) in [(10, 40.0), (20, 9.0), (30, 5.0), (40, 3.5), (50, 2.0), (60, 1.0)] {
            cpu[index] = ms
            steps[index] = ["ws.model": ms / 2]
        }
        let out = ListBenchFrameSteps.busiest(cpu: cpu, steps: steps)
        let p95 = ListBenchFrameStats.percentile(cpu.sorted(), 0.95)
        #expect(out["cpuFrame.p95.cpu"] == p95)
        #expect(out["cpuFrame.p95.at"] == 60)
        #expect(out["cpuFrame.p95.ws.model"] == 0.5)
        #expect(out["cpuFrame.top1.at"] == 10)
        #expect(out["cpuFrame.top1.ws.model"] == 20)
        #expect(out["cpuFrame.top6.cpu"] == 1.0)
        #expect(out["cpuFrame.top7.cpu"] == nil)
    }

    @Test func noFramesNoKeys() {
        #expect(ListBenchFrameSteps.busiest(cpu: [], steps: []).isEmpty)
    }
}
#endif
