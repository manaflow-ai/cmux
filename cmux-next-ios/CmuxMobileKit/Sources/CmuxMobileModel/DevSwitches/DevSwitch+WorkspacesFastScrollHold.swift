import Foundation

extension DevSwitch {
    /// Whether a change of the Workspaces list's structure lands in the frame it arrives in (the
    /// default) or waits while the list moves too fast to read (`ListMotion`, an experiment).
    public static let workspacesFastScrollHold = DevSwitch("workspaces.fastScrollHold", title: "Workspaces Fast Scroll Hold", default: "off", [
        "off": "Off (every change at once)", "on": "On (structure waits for a fast scroll to slow)",
        "list": "List applies only (the Mac's trees do not wait)",
    ])
}
