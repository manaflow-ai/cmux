public extension ActionInvocation {
    /// This invocation for a command that runs in a pane. One that names only a workspace (a workspace's own menu)
    /// names the pane `pane` answers for it instead; nil when that is nil, so the caller refuses and the command never
    /// runs in the workspace the person happens to be in. Any other invocation comes back as it is.
    func aimedAtPane(_ pane: (_ workspace: ActionTargetRef) -> String?) -> ActionInvocation? {
        guard let target, target.kind == .workspace, self["tab"]?.targetValue == nil, self["pane"]?.targetValue == nil else { return self }
        guard let id = pane(target) else { return nil }
        var aimed = self
        aimed.target = ActionTargetRef(kind: .pane, id: id)
        return aimed
    }
}
