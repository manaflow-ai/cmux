import Foundation

extension DevSwitch {
    /// The live performance dashboard's sampler (`PerfDashboardSampler`): memory, CPU, frames and the
    /// named `cmux.perf.*` numbers, posted once a second to `scripts/perf-dashboard.py` on the Mac whose
    /// address is in the `perf.dashboard.host` switch. Off does nothing at all.
    public static let perfDashboard = DevSwitch("perf.dashboard", title: "Perf Dashboard", default: "off", [
        "off": "Off", "on": "On (posts to perf.dashboard.host)",
    ])
}
