import Foundation

extension DevSwitch {
    /// Whose scroll indicator the Workspaces list shows, and over what. The list holds only the
    /// pages of workspaces around the screen (`workspaces.paging`). `app`: the app draws the
    /// indicator, at the place in the whole list, and a finger drags it through the whole list
    /// (`WorkspacesScrollKnob`). `length`: the list is as long as all its rows (its layout keeps
    /// room for the rows it does not hold, and the pages under the screen come in the frame it
    /// reaches them), so the system's own indicator is at the place in the whole list and a
    /// finger drags it through all of it (`WorkspacesListLength`). `system`: the system's, on the
    /// list as long as its pages: the place in those. `proxy`: the system's indicator of an empty
    /// scroll view over the list that is as long as all the rows (`WorkspacesIndicatorProxy`).
    ///
    /// cmux INTERNAL chooses between `app` and `length` in Settings > Internal
    /// (`InternalSettings`); this switch, where a build has it, comes first.
    public static let workspacesKnob = DevSwitch("workspaces.knob", title: "Workspaces Scroll Indicator", default: "app", [
        "app": "Drawn by the app: the place in the whole list",
        "length": "The system's, on a list as long as all its rows",
        "system": "The system's: the place in the pages held",
        "proxy": "The system's, of an empty scroll view over the list",
    ])
}
