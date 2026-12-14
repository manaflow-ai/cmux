import Foundation

extension DevSwitch {
    /// Whether the Workspaces page stops following the Macs while it is not on screen (under a
    /// pushed workspace or chat, or behind another tab): its rows, toolbar and watches read
    /// nothing then, and catch up as the page starts to show again. Read at launch.
    public static let workspacesCoveredPause = DevSwitch("workspaces.coveredPause", title: "Workspaces Pause When Covered", default: "off", [
        "off": "Off (the page follows the Macs while covered)", "on": "On (a covered page waits; catches up as it shows; next launch)",
    ])
}
