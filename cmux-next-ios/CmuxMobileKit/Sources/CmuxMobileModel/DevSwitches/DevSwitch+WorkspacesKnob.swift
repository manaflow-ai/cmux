import Foundation

extension DevSwitch {
    /// Whose scroll indicator the Workspaces list shows, and over what. The list holds only the
    /// pages of workspaces around the screen (`workspaces.paging`), and the system's indicator
    /// shows the place in those (`system`). `length`: the list is as long as all its rows (its
    /// layout keeps room for the rows it does not hold, and the pages under the screen come in the
    /// frame it reaches them), so the system's own indicator is at the place in the whole list and
    /// a finger drags it through all of it (`WorkspacesListLength`). `proxy`: the system's
    /// indicator of an empty scroll view over the list that is as long as all the rows
    /// (`WorkspacesIndicatorProxy`); the list keeps its pages and its length. The app draws no
    /// indicator of its own with any value.
    public static let workspacesKnob = DevSwitch("workspaces.knob", title: "Workspaces Scroll Indicator", default: "system", [
        "system": "The system's: the place in the pages held",
        "length": "The system's, on a list as long as all its rows",
        "proxy": "The system's, of an empty scroll view over the list",
    ])
}
