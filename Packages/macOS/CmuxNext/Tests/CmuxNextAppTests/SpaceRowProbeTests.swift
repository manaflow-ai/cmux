import AppKit
@testable import CmuxNextApp
@testable import CmuxNextSidebar
import Testing

/// Throwaway: what one space switch costs, and why the kept page is not taken.
@MainActor @Suite(.serialized)
struct SpaceRowProbeTests {
    @Test(arguments: [20, 50, 826])
    func oneSwitch(_ total: Int) async throws {
        let bench = try await SpaceSwitchBench(total: total, panes: true, registered: true)
        defer { bench.close() }
        let samples = try await bench.run(rounds: 14)
        for (round, s) in samples.enumerated() {
            print("SPACE-PROBE-TIME n=\(total) round=\(round) wall=\(s.wallMs) sync=\(s.syncMs) cpu=\(s.cpuMs) draw=\(s.drawMs) layout_rows=\(s.counters["layout_rows"] ?? 0)")
        }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        print("SPACE-PROBE-MEDIAN n=\(total) wall=\(median(samples.map(\.wallMs))) sync=\(median(samples.map(\.syncMs))) cpu=\(median(samples.map(\.cpuMs))) draw=\(median(samples.map(\.drawMs)))")
    }
}
