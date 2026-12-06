import Foundation

extension DevSwitch {
    /// Whose scroll indicator the Workspaces list shows. The list holds only the pages of
    /// workspaces around the screen (`workspaces.paging`), and the system's indicator shows the
    /// place in those. `length`: the list is as long as all its rows (its layout keeps room for
    /// the rows it does not hold, and the pages under the screen come in the frame it reaches
    /// them), so the system's own indicator is at the place in the whole list and a finger drags
    /// it through all of it (`WorkspacesListLength`). `app`: the app draws its own, at the place
    /// in the whole list (`WorkspacesScrollKnob`); with VoiceOver on, the system's stays. `proxy`:
    /// the system's indicator of an empty scroll view over the list that is as long as all the
    /// rows (`WorkspacesIndicatorProxy`); the list keeps its pages and its length.
    public static let workspacesKnob = DevSwitch("workspaces.knob", title: "Workspaces Scroll Indicator", default: "app", [
        "app": "Drawn by the app: the place in the whole list",
        "length": "The system's, on a list as long as all its rows",
        "proxy": "The system's, of an empty scroll view over the list",
        "system": "The system's: the place in the pages held",
    ])
}
