import Foundation

extension DevSwitch {
    /// What the Workspaces list's scroll indicator shows. The list holds only the pages of
    /// workspaces around the screen (`workspaces.paging`), and by itself the system's indicator
    /// shows the place in those. `list`: its track is set to the stretch those pages cover, so it
    /// shows the place in the whole list (`WorkspacesListController.placeKnob`).
    public static let workspacesKnob = DevSwitch("workspaces.knob", title: "Workspaces Scroll Indicator", default: "list", [
        "list": "The place in the whole list", "pages": "The place in the pages held (earlier)",
    ])
}
