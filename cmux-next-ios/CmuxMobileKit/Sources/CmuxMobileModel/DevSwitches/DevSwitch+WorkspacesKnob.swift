import Foundation

extension DevSwitch {
    /// Whose scroll indicator the Workspaces list shows. The list holds only the pages of
    /// workspaces around the screen (`workspaces.paging`), and the system's indicator shows the
    /// place in those. `app`: the app draws its own, at the place in the whole list, and a finger
    /// drags it through the whole list (`WorkspacesScrollKnob`). With VoiceOver on, the system's
    /// stays whatever this says.
    public static let workspacesKnob = DevSwitch("workspaces.knob", title: "Workspaces Scroll Indicator", default: "app", [
        "app": "Drawn by the app: the place in the whole list", "system": "The system's: the place in the pages held",
    ])
}
