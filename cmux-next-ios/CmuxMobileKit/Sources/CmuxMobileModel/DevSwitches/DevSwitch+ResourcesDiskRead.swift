import Foundation

extension DevSwitch {
    /// Where the resource telemetry's free disk space is read (builds that sample it): on the main
    /// thread as the sample is taken, or away from it, the sample carrying the reading before.
    /// Read at launch by CmuxMobileResources.
    public static let resourcesDiskRead = DevSwitch("resources.diskRead", title: "Resources Disk Space Read", default: "now", [
        "now": "On the main thread, in the sample", "away": "Away from the main thread (one sample late; next launch)",
    ])
}
