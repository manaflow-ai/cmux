#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxNextSettings
import Foundation

/// The sidebar list bench (reports/metal-sidebar/PLAN.md) in its own window (``SidebarListBenchHost``): today's list
/// (``SidebarListBenchSubject``, renderer `old`) driven by ``ListBenchDriver``.
///
/// - At launch: `CMUX_LIST_BENCH=all` (or a phase list), `CMUX_LIST_BENCH_FIXTURES`, `CMUX_LIST_BENCH_APPEARANCE`,
///   `CMUX_LIST_BENCH_OUT=/path.jsonl`; `CMUX_LIST_BENCH_EXIT=1` quits the app after the run.
/// - `debug.list_bench {run: true, phases?, fixtures?, appearances?, out?}`: the same run, answered when it ends with
///   its `LISTBENCH` lines. `{pose: STATE, appearance?}`: one still state (``SidebarListBenchSubject/pose(_:)``).
///   `{renderer: "metal" | "old"}` (alone or with either): draws the bench's list with Metal or with views.
///
/// Next to the results file, `<out>.phases.jsonl` gets one line per phase start and end with the wall clock, so a
/// screen recording of the run is cut by phase.
@MainActor
public final class SidebarListBenchSession {
    public let subject: SidebarListBenchSubject

    public init(sidebar: SidebarView) {
        subject = SidebarListBenchSubject(sidebar: sidebar)
    }

    /// The environment's run, when `CMUX_LIST_BENCH` asks for one; quits after it with `CMUX_LIST_BENCH_EXIT=1`.
    public func runFromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) async {
        guard let options = ListBenchDriver.Options.fromEnvironment(environment) else { return }
        _ = await run(options)
        if environment["CMUX_LIST_BENCH_EXIT"] == "1" { NSApp.terminate(nil) }
    }

    /// `debug.list_bench`.
    public func handle(_ params: [String: JSONValue]) async -> JSONValue {
        if let renderer = params["renderer"]?.stringValue {
            SidebarMetalList.force(subject.list, renderer == "metal")
            if params["run"] == nil, params["pose"] == nil {
                return .object(["renderer": .string(subject.list.metal == nil ? "old" : "metal")])
            }
        }
        if let state = params["pose"]?.stringValue {
            var answer: [String: Any] = [:]
            if let appearance = params["appearance"]?.stringValue {
                let look = await setAppearance(appearance)
                answer["theme_dark"] = look.dark
                answer["theme_route"] = look.route
            }
            answer.merge(subject.pose(state)) { _, pose in pose }
            return JSONValue(foundation: answer) ?? .null
        }
        guard params["run"]?.boolValue == true else { return .object(["error": .string("use run or pose")]) }
        func list(_ key: String, _ fallback: [String]) -> [String] {
            params[key]?.arrayValue?.compactMap(\.stringValue) ?? fallback
        }
        let options = ListBenchDriver.Options(phases: list("phases", ListBenchDriver.Options.allPhases),
                                              fixtures: list("fixtures", ["n50", "n500", "n5000"]),
                                              appearances: list("appearances", ["light", "dark"]),
                                              out: params["out"]?.stringValue.map { URL(fileURLWithPath: $0) })
        let lines = await run(options)
        return .object(["records": .number(Double(lines.count)), "lines": .array(lines.map { .string($0) })])
    }

    private func run(_ options: ListBenchDriver.Options) async -> [String] {
        var options = options
        options.host = Self.host(subject.hostView.window)
        let measured: any ListBenchSubject
        if let metal = SidebarMetalListBenchSubject.wrapping(subject) { measured = metal } else { measured = subject }
        return await ListBenchDriver(subject: measured, options: options).runLines()
    }

    /// The look for a still: the app's appearance, a second for the resolver and the scopes to repaint, then the check.
    private func setAppearance(_ appearance: String) async -> ListBenchAppearance.Look {
        ListBenchAppearance.begin(appearance)
        let frames = ListBenchFrames(view: subject.hostView)
        frames.start()
        await frames.idle(1)
        frames.stop()
        return ListBenchAppearance.settle(appearance, view: subject.hostView)
    }

    /// The Mac, its OS, the list's screen (refresh, scale) and the window size, for each record.
    static func host(_ window: NSWindow?) -> [String: String] {
        func sysctl(_ name: String) -> String {
            var size = 0
            sysctlbyname(name, nil, &size, nil, 0)
            var bytes = [UInt8](repeating: 0, count: max(size, 1))
            sysctlbyname(name, &bytes, &size, nil, 0)
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        var host = ["model": sysctl("hw.model"), "host": sysctl("kern.hostname"),
                    "os": ProcessInfo.processInfo.operatingSystemVersionString,
                    "cpus": "\(ProcessInfo.processInfo.activeProcessorCount)"]
        if let screen = window?.screen {
            host["refreshHz"] = "\(screen.maximumFramesPerSecond)"
            host["scale"] = "\(screen.backingScaleFactor)"
            host["screen"] = "\(Int(screen.frame.width))x\(Int(screen.frame.height))"
        }
        if let window { host["window"] = "\(Int(window.frame.width))x\(Int(window.frame.height))" }
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { host["load1"] = String(format: "%.2f", load[0]) }
        return host
    }
}
#endif
