public import CmuxNextDaemon
public import CmuxNextSidebar

// The daemon's workspace models behind `SidebarRowIdentities`: the rows pass asks the table for a workspace's key and
// resource id where it read `WorkspaceModel.key` and `.resourceID` (which space shows a workspace, and where the
// sidebar document places it), so it holds no registration per workspace. Each function takes the table as an
// optional: nil reads the models, exactly as before the table existed.
extension SidebarRowIdentities {
    /// A table over `WorkspaceModel`s. `schedule` as in ``init(read:schedule:)``.
    public static func workspaces(schedule: Schedule? = nil) -> SidebarRowIdentities {
        SidebarRowIdentities(read: { model in
            guard let workspace = model as? WorkspaceModel else { return Identity() }
            return Identity(key: workspace.key?.rawValue, resource: workspace.resourceID?.rawValue)
        }, schedule: schedule)
    }

    /// `workspace`'s resource id: `identities`' kept one, or the model's own without a table.
    static func resource(of workspace: WorkspaceModel, _ identities: SidebarRowIdentities?) -> String? {
        guard let identities else { return workspace.resourceID?.rawValue }
        return identities.identity(of: workspace).resource
    }
}

extension RoomMembership {
    /// ``visible(_:in:local:remotes:)`` with each workspace's key asked of `identities`; nil reads the models.
    @MainActor public func visible(_ ids: [String], in profile: ProfileID, local: DaemonStore, remotes: @escaping () -> [DaemonStore],
                                   identities: SidebarRowIdentities?) -> [String] {
        guard let identities else { return visible(ids, in: profile, local: local, remotes: remotes) }
        var lookup = WorkspaceLookup(local, remotes: remotes)
        return ids.filter { id in
            guard let (workspace, store) = lookup.find(id), let session = store.registryID else { return true }
            return contains(Workspace(session: session, key: identities.identity(of: workspace).key ?? workspace.id), in: profile)
        }
    }

    /// ``listed(_:in:)`` with each workspace's key asked of `identities`; nil reads the models.
    @MainActor public func listed(_ store: DaemonStore, in profile: ProfileID, identities: SidebarRowIdentities?) -> [WorkspaceModel] {
        guard let identities, let session = store.registryID else { return listed(store, in: profile) }
        return store.workspaces.filter { contains(Workspace(session: session, key: identities.identity(of: $0).key ?? $0.id), in: profile) }
    }
}
