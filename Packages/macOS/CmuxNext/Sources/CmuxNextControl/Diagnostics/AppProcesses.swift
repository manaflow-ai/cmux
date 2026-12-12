public import CmuxNextSettings
public import CmuxNextWakeups
import Darwin
import Foundation

/// This app, its Chromium helpers, and the bundled cmux-tui (daemon and
/// terminal hosts). Every function here makes system calls: call them off the
/// main thread (``BackgroundWork``, the busy watchdog's sampling queue).
public nonisolated struct AppProcesses {
    public nonisolated init() {}
    public struct Sample: Sendable {
        public var kind: String
        public var usage: ProcessUsage

        public var json: JSONValue {
            [
                "kind": .string(kind), "pid": JSONValue(Int(truncatingIfNeeded: usage.pid)), "parent": JSONValue(Int(truncatingIfNeeded: usage.parent)),
                "name": .string(usage.name),
                "cpu_ms": .number(Double(usage.cpuNanos) / 1e6),
                "wakeups": JSONValue(Int(truncatingIfNeeded: usage.wakeups)),
                "footprint_mb": .number(Double(usage.physFootprint) / 1_048_576),
                "uptime_ns": JSONValue(Int(truncatingIfNeeded: usage.uptimeNanos)),
            ]
        }
    }

    /// Chromium helper kinds, from the helper app's name.
    public static func helperKind(_ path: String) -> String? {
        guard path.contains(" Helper") else { return nil }
        for kind in ["Renderer", "GPU", "Plugin", "Alerts"] where path.contains("(\(kind))") {
            return "cef-\(kind.lowercased())"
        }
        return "cef-helper"
    }

    /// Chromium helpers for the busy watchdog. Which tab a renderer serves
    /// is not known here (Chromium assigns renderers per site), so the label
    /// is the helper kind.
    public static func chromiumHelpers() -> [BusyWatchdog.Helper] {
        ProcessUsage.children(of: getpid()).compactMap { pid in
            guard let path = ProcessUsage.path(of: pid), let kind = helperKind(path) else { return nil }
            return BusyWatchdog.Helper(pid: pid, label: kind)
        }
    }

    /// ``sample()`` as the perf counters read it (``PerfCounters``).
    public static func counted() -> [PerfCounters.Process] {
        sample().map { PerfCounters.Process(pid: $0.usage.pid, kind: $0.kind, name: $0.usage.name, cpuNanos: $0.usage.cpuNanos,
                                            wakeups: $0.usage.wakeups, footprintBytes: $0.usage.physFootprint) }
    }

    public static func sample() -> [Sample] {
        let me = getpid()
        var out: [Sample] = []
        if let usage = ProcessUsage.sample(me) { out.append(Sample(kind: "app", usage: usage)) }
        for child in ProcessUsage.children(of: me) {
            guard let usage = ProcessUsage.sample(child), let kind = helperKind(usage.path) else { continue }
            out.append(Sample(kind: kind, usage: usage))
        }
        let bin = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin").path + "/"
        let tui = ProcessUsage.processes(pathPrefix: bin).compactMap(ProcessUsage.sample)
        for usage in tui {
            // Terminal hosts run the same binary with `__terminal-host`.
            let isHost = ProcessUsage.arguments(of: usage.pid).contains { $0.hasPrefix("__terminal-host") }
            out.append(Sample(kind: isHost ? "terminal-host" : "daemon", usage: usage))
        }
        return out
    }
}
