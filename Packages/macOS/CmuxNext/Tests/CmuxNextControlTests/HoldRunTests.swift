import Foundation
import Testing

/// Probe, never merged: runs all other tests in a child process with `width` tests at once (0: no limit).
enum HoldRun {
    static func run(width: Int, filter: String = "CmuxNextControlTests\\.", skip: String = #"RunOfAll|OwnHoldProbe|CmuxNextControlTests\.(MainThreadWatchdogPolicyTests|MainThreadWatchdogTests|MainThreadWatchdogTaskWakeTests|MainTaskBoardSpanTests|ActionBudgetSpanTests|ControlLaneTests|MainFrameBudgetTests|MainActorWorkQueueTests|HangEpisode[A-Za-z]*Tests|ActionBatchTests|ActionRunCreatedTests|TerminalStartDeadlineTests|LayoutCacheWriteMainThreadCostTests|LayoutCacheFlushNowOffMainTests|NestedRunLoopWatchTests)/"#, set: [String: String] = [:]) throws {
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
@Suite struct RunOfAllHeldNoFixTests { @Test func run() throws { try HoldRun.run(width: 0, set: hold.merging(["CMUX_PROBE_NOFIX": "1"]) { $1 }) } }
@Suite struct RunOfAllHeldFixTests { @Test func run() throws { try HoldRun.run(width: 0, set: hold) } }
/// The run as it is, three times each way in turn.
@Suite struct RunOfAllBothWaysTests { @Test func run() throws {
    for _ in 0 ..< 3 {
        try HoldRun.run(width: 0, set: ["CMUX_PROBE_NOFIX": "1"])
        try HoldRun.run(width: 0)
    }
} }
/// The quit reply suite ten times beside the nested run loop suite, then ten times without it.
@Suite struct RunOfAllQuitBesideNestedTests { @Test func run() throws {
    for _ in 0 ..< 10 { try HoldRun.run(width: 0, filter: #"CmuxNextControlTests\.(QuitReplyWatchdogTests|NestedRunLoopWatchTests)/"#, skip: "RunOfAll") }
    for _ in 0 ..< 10 { try HoldRun.run(width: 0, filter: #"CmuxNextControlTests\.QuitReplyWatchdogTests/"#, skip: "RunOfAll") }
} }
