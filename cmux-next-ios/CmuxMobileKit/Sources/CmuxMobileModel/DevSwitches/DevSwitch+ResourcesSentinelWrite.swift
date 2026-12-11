import Foundation

extension DevSwitch {
    /// Where the launch sentinel's foreground beat (every 30 s while the app is on screen) is written:
    /// on the main thread, or away from it. The launch's own write, a move to the background and the
    /// app's end are written before they return either way. Read at launch by CmuxMobileResources.
    public static let resourcesSentinelWrite = DevSwitch("resources.sentinelWrite", title: "Launch Sentinel Beat Write", default: "now", [
        "now": "On the main thread", "away": "Away from the main thread (next launch)",
    ])
}
