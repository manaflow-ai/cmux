import CmuxNextDaemon

/// What the default name op (`SidebarMapping.nextWorkspaceName`, cmux-app-workspace-creation `naming.rs`) is sent
/// for a machine's workspaces: one entry per workspace but the home workspace, each name only as far as the op reads
/// it. At 1,200 workspaces, encoding every name was a stall of 97 ms on each New Workspace.
///
/// The op's answer is `max(highest, count) + 1`. `count` is the number of non-home workspaces plus the reserved names
/// that no workspace has; `highest` is the highest `N` of a `workspace-N` name among the workspaces and those reserved
/// names. A name with the default prefix, and a name that a reserved name equals, is sent as it is. Any other name is
/// sent as one placeholder that has no default prefix and is no reserved name. So each workspace still sends one entry
/// (`count` is the same); a replaced name gave no `N` and its placeholder gives none (`highest` is the same); and a
/// reserved name matches the same workspaces as before (the reserved names that no workspace has are the same).
enum WorkspaceNamingInput {
    /// One workspace as the op reads it (its `ListedWorkspace`).
    nonisolated struct Listed: Encodable, Sendable {
        var name: String
        var kind: String?
    }

    /// The entries of `workspaces` for the op, with `reserved`, the names given to creates not listed yet.
    static func listed(_ workspaces: [WorkspaceModel], reserved: [String]) -> [Listed] {
        let reservedNames = Set(reserved)
        var placeholder = ""
        while reservedNames.contains(placeholder) { placeholder += "_" }
        var listed: [Listed] = []
        listed.reserveCapacity(workspaces.count)
        for workspace in workspaces where workspace.kind != SidebarMapping.homeKind {
            let name = workspace.name
            let kept = name.hasPrefix(SidebarMapping.defaultNamePrefix) || reservedNames.contains(name)
            listed.append(Listed(name: kept ? name : placeholder, kind: nil))
        }
        return listed
    }
}
