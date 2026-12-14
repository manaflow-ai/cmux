import Foundation

extension DevSwitch {
    /// When the minute clock's tick (every relative time redraws on it) lands: at the minute mark
    /// whatever the app is doing, or once the main run loop is back in its default mode, so a
    /// tick never lands inside a scroll. Read at launch.
    public static let clockTick = DevSwitch("clock.tick", title: "Minute Clock Tick", default: "now", [
        "now": "At the minute mark", "idle": "After a scroll ends (default run loop mode; next launch)",
    ])
}
