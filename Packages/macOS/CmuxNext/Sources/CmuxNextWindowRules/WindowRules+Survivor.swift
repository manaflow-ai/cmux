/// The window a workspace close's undo toast shows in (`window_workspace_survivor`), asked with the facts it decides on.
extension WindowRules {
    /// The window (index into `windows`, each its workspaces) that keeps a workspace after `closing` closes, the active
    /// one first; nil when every window closes. What goes to Rust for each window is ``survivorFacts(_:closing:)``.
    public func survivor(active: Int?, members windows: [[String]], closing: [String]) -> Int? {
        survivor(active: active, windows: Self.survivorFacts(windows, closing: closing), closing: closing)
    }

    /// What the survivor rule reads of each window: whether it keeps a workspace after `closing`, sent as the first
    /// workspace of it that is not closing (`[]`: none stays). The rule's answer is the whole lists' answer: a window
    /// stays when any of its workspaces is not closing. A press sent every open window's whole member list as JSON
    /// (about 1,540 ids in a large session) for that one fact; the walk stops at a window's first staying workspace,
    /// which for a single close is its first or second.
    public static func survivorFacts(_ windows: [[String]], closing: [String]) -> [[String]] {
        let closing = Set(closing)
        return windows.map { members in members.first { !closing.contains($0) }.map { [$0] } ?? [] }
    }
}
