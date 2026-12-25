import Foundation
import Testing

/// Probe, never merged: runs this bundle's other tests in a child process with `width` tests at once (0: no limit).
enum ControlWidthProbe {
    static func run(width: Int) throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        while let at = arguments.firstIndex(where: { $0 == "--filter" || $0 == "--skip" }) { arguments.removeSubrange(at...(at + 1)) }
        arguments += ["--filter", "CmuxNextControlTests\\.", "--skip", "WidthProbe"]
        var environment = ProcessInfo.processInfo.environment
        environment["SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"] = width == 0 ? nil : String(width)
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
@Suite struct WidthProbeANoneTests { @Test func run() throws { try ControlWidthProbe.run(width: 0) } }
@Suite struct WidthProbeA8Tests { @Test func run() throws { try ControlWidthProbe.run(width: 8) } }
@Suite struct WidthProbeA4Tests { @Test func run() throws { try ControlWidthProbe.run(width: 4) } }
@Suite struct WidthProbeA1Tests { @Test func run() throws { try ControlWidthProbe.run(width: 1) } }
@Suite struct WidthProbeB8Tests { @Test func run() throws { try ControlWidthProbe.run(width: 8) } }
@Suite struct WidthProbeBNoneTests { @Test func run() throws { try ControlWidthProbe.run(width: 0) } }
@Suite struct WidthProbeB4Tests { @Test func run() throws { try ControlWidthProbe.run(width: 4) } }
