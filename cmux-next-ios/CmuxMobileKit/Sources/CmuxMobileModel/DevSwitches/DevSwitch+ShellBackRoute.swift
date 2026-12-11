import Foundation

extension DevSwitch {
    /// How a workspace screen's Back button leaves for the Workspaces list (CmuxMobileWorkspaces
    /// `WorkspaceLeave`). `path`: today's: the stack's path is emptied, SwiftUI updates for it
    /// (35 to 42 ms of main-thread CPU on the open bench, 2026-12-11), and the pop starts in the
    /// frame after, inside the tab bar's show. `direct`: the navigation controller is asked to pop
    /// in the tap's own frame, as the back swipe does, the tab bar is told to show with it, and
    /// SwiftUI learns of the new path when the pop has landed. Read once a launch.
    public static let shellBackRoute = DevSwitch("shell.backRoute", title: "Workspace Back Button", default: "path", [
        "path": "Empties the path; the pop follows",
        "direct": "Pops at once; the path follows",
    ])
}
