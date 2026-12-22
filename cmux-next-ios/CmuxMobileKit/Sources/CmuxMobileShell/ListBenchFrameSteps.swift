// DEBUG and Demo builds only: what the list bench's busiest frames of a phase spent their main-thread time on.
#if os(iOS) && DEBUG
import Foundation

/// A phase's frames that decide its CPU numbers, each with the named steps that ran in it
/// (`ListApplyProbe.frameSteps`): the frame at the p95 rank (`ListBenchFrameStats.percentile`'s nearest rank) and
/// the `count` busiest. Counter keys: `cpuFrame.p95.cpu`, `cpuFrame.p95.at` (the frame's place in the phase),
/// `cpuFrame.p95.<step>`, and the same under `cpuFrame.top1` ... `cpuFrame.top<count>`.
enum ListBenchFrameSteps {
    static func busiest(cpu: [Double], steps: [[String: Double]], count: Int = 6) -> [String: Double] {
        guard !cpu.isEmpty else { return [:] }
        let order = cpu.indices.sorted { cpu[$0] > cpu[$1] || (cpu[$0] == cpu[$1] && $0 < $1) }
        var out: [String: Double] = [:]
        func put(_ name: String, _ index: Int) {
            out["cpuFrame.\(name).cpu"] = round2(cpu[index])
            out["cpuFrame.\(name).at"] = Double(index)
            for (step, ms) in index < steps.count ? steps[index] : [:] { out["cpuFrame.\(name).\(step)"] = round2(ms) }
        }
        for (rank, index) in order.prefix(count).enumerated() { put("top\(rank + 1)", index) }
        // The p95 by nearest rank counts from the cheapest: the frame `cpu.count - rank` places from the top.
        let rank = Int((0.95 * Double(cpu.count)).rounded(.up))
        put("p95", order[min(order.count - 1, max(0, cpu.count - rank))])
        return out
    }

    private static func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
#endif
