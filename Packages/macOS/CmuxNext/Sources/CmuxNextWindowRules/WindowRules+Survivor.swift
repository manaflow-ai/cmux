/// The window a workspace close's undo toast shows in (`window_workspace_survivor`), asked with the facts it decides on.
extension WindowRules {
    /// The window (index into `windows`, each its workspaces) that keeps a workspace after `closing` closes, the active
    /// one first; nil when every window closes. What goes to Rust for each window is ``survivorFacts(_:closing:)``.
    public func survivor(active: Int?, members windows: [[String]], closing: [String]) -> Int? {
        survivor(active: active, windows: Self.survivorFacts(windows, closing: closing), closing: closing)
    }

    /// What the survivor rule reads of each window: whether it keeps a workspace after `closing`.
    public static func survivorFacts(_ windows: [[String]], closing: [String]) -> [[String]] {
        windows
    }
}
