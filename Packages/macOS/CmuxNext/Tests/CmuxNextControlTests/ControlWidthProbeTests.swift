import Foundation
import Testing

/// Probe, never merged: runs this bundle's other tests in a child process with `width` tests at once (0: no limit).
enum ControlWidthProbe {
    static func run(width: Int, filter: String = "CmuxNextControlTests\\.", skip: String = "WidthProbe", set: [String: String] = [:]) throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        while let at = arguments.firstIndex(where: { $0 == "--filter" || $0 == "--skip" }) { arguments.removeSubrange(at...(at + 1)) }
        arguments += ["--filter", filter, "--skip", skip]
        var environment = ProcessInfo.processInfo.environment
        environment["SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"] = width == 0 ? nil : String(width)
        for (key, value) in set { environment[key] = value }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = arguments
        child.environment = environment
        var load = [0.0, 0.0, 0.0]
        getloadavg(&load, 3)
        print("=== width \(width) starts, load \(load), \(arguments)")
        let clock = ContinuousClock(), began = clock.now
        try child.run()
        child.waitUntilExit()
        getloadavg(&load, 3)
        print("=== width \(width) ends, exit \(child.terminationStatus), \(clock.now - began), load \(load)")
    }
}
private let holders = "LayoutCacheWriteMainThreadCostTests|LayoutCacheFlushNowOffMainTests"
private let hold = ["CMUX_PROBE_HOLD": "22"]
@Suite struct WidthProbeAHeldNoFixTests { @Test func run() throws { try ControlWidthProbe.run(width: 0, set: hold.merging(["CMUX_PROBE_NOFIX": "1"]) { $1 }) } }
@Suite struct WidthProbeBHeldFixTests { @Test func run() throws { try ControlWidthProbe.run(width: 0, set: hold) } }
@Suite struct WidthProbeCFixTests { @Test func run() throws { try ControlWidthProbe.run(width: 0) } }
@Suite struct WidthProbeDFixNoSpinTests { @Test func run() throws { try ControlWidthProbe.run(width: 0, skip: "WidthProbe|" + holders) } }
@Suite struct WidthProbeESpinAloneTests { @Test func run() throws { try ControlWidthProbe.run(width: 1, filter: "CmuxNextControlTests\\.(" + holders + ")") } }
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CMUX_PROBE_HOLD"] != nil)) @MainActor struct HeldMainThreadTests {
    @Test func aTestHoldsTheMainThread() { Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["CMUX_PROBE_HOLD"] ?? "0") ?? 0) }
}
