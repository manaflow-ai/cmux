import Foundation

extension DevSwitch {
    /// Settings > Developer > Performance: the in-app performance monitor (CPU, memory, frames, the
    /// Workspaces list's shifts and stalls) and the dashboard server that reports it (`PerfTools`).
    public static let perfMonitor = DevSwitch("perf.monitor", title: "Performance Monitor", default: "off", [
        "off": "Off", "on": "On",
    ])
}
