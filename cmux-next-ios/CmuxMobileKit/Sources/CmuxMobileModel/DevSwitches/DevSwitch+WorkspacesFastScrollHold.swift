import Foundation

extension DevSwitch {
    /// Whether a change of the Workspaces list's structure waits while the list moves too fast
    /// to read (`ListMotion`), or lands in the frame it arrives in.
    public static let workspacesFastScrollHold = DevSwitch("workspaces.fastScrollHold", title: "Workspaces Fast Scroll Hold", default: "on", [
        "on": "On (structure waits for a fast scroll to slow)", "list": "List applies only (the Mac's trees do not wait)",
        "off": "Off (every change at once)",
    ])
}
