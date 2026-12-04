import Foundation

extension DevSwitch {
    /// Neighbor tabs stay live while sliding between tabs, or show snapshots.
    public static let tabsLiveNeighbors = DevSwitch("tabs.liveNeighbors", title: "Live Neighbor Tabs", default: "off", [
        "on": "On", "off": "Off (snapshots)",
    ])
}
