public import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextLayout
public import CmuxNextSidebar

/// Machine lookup seam used by ``WorkspaceLayoutRefs`` without referencing `MachineRegistry` directly.
@MainActor
public protocol WorkspaceRefMachines: AnyObject {
    var local: DaemonService { get }
    func workspace(id: String) -> (WorkspaceModel, DaemonService)?
    func firstRemote(where holds: (DaemonService) -> Bool) -> DaemonService?
    func forEachRemoteDaemon(_ body: (DaemonService) -> Void)
}

/// The one place that converts between a sidebar workspace id
/// (`WorkspaceModel.id`, the durable key) and the layout's workspace ref,
/// the qualified public id `<session>:ws_…` (spec sidebar-sections.md 4,
/// PINNED-ITEMS-END-TO-END amendment 1). Writing refs (pin, Add to Top,
/// drag), resolving them (item info, activation, the list projection) and
/// the legacy pin migration all go through it.
@MainActor
public struct WorkspaceLayoutRefs {
    public let machines: any WorkspaceRefMachines

    public init(machines: any WorkspaceRefMachines) {
        self.machines = machines
    }

    /// `<session>:<ws_…>`.
    public nonisolated static func qualified(session: String, resource: String) -> String { "\(session):\(resource)" }

    /// The session and resource of a qualified value; nil without a colon.
    public nonisolated static func split(_ value: String) -> (session: String, resource: String)? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let session = String(value[..<colon]), resource = String(value[value.index(after: colon)...])
        return session.isEmpty || resource.isEmpty ? nil : (session, resource)
    }

    /// The layout ref of a workspace, or nil when its daemon has no
    /// session id or the workspace no resource id (such a workspace cannot
    /// be referenced across devices).
    public func ref(for workspace: WorkspaceModel, on daemon: DaemonService) -> LayoutItemRef? {
        guard let session = daemon.store.registryID, let resource = workspace.resourceID?.rawValue else { return nil }
        return .workspace(Self.qualified(session: session, resource: resource))
    }

    /// The layout ref of sidebar workspace `id`.
    public func ref(forWorkspace id: String) -> LayoutItemRef? {
        machines.workspace(id: id).flatMap { ref(for: $0.0, on: $0.1) }
    }

    /// The open workspace a ref names, or nil (closed, another device's
    /// session, or not a workspace ref). O(1) per matching daemon via
    /// `DaemonStore.workspace(resourceID:)`, without scanning every workspace.
    public func workspace(for ref: LayoutItemRef) -> (WorkspaceModel, DaemonService)? {
        guard ref.kind == LayoutItemRef.workspaceKind, let (session, resource) = Self.split(ref.value) else { return nil }
        return workspace(session: session, resource: ResourceID(rawValue: resource))
    }

    /// Resolves `(session, resource)` in O(1) via `StoreIndex.workspacesByResource`, checking
    /// `local` first so the common path allocates no daemon arrays and touches no remote stores.
    private func workspace(session: String, resource: ResourceID) -> (WorkspaceModel, DaemonService)? {
        if machines.local.store.registryID == session,
           let workspace = machines.local.store.workspace(resourceID: resource) {
            return (workspace, machines.local)
        }
        var found: (WorkspaceModel, DaemonService)?
        _ = machines.firstRemote { daemon in
            guard daemon.store.registryID == session,
                  let workspace = daemon.store.workspace(resourceID: resource) else { return false }
            found = (workspace, daemon)
            return true
        }
        return found
    }

    /// Resolves `(session, resource)` against `local` first, then a lazily built session -> remote
    /// daemons index so multi-ref lookups stay O(1) even with many connected remote machines.
    private func workspace(session: String, resource: ResourceID,
                           remotesBySession: inout [String: [DaemonService]]?) -> (WorkspaceModel, DaemonService)? {
        if machines.local.store.registryID == session,
           let workspace = machines.local.store.workspace(resourceID: resource) {
            return (workspace, machines.local)
        }
        guard machines.firstRemote(where: { _ in true }) != nil else { return nil }
        let bySession = remotesBySession ?? remoteDaemonsBySession()
        if remotesBySession == nil { remotesBySession = bySession }
        guard let daemons = bySession[session] else { return nil }
        for daemon in daemons {
            if let workspace = daemon.store.workspace(resourceID: resource) { return (workspace, daemon) }
        }
        return nil
    }

    /// Remote daemons grouped by `registryID` in `MachineRegistry.remoteDaemons` order, without
    /// allocating intermediate daemon arrays.
    private func remoteDaemonsBySession() -> [String: [DaemonService]] {
        var bySession: [String: [DaemonService]] = [:]
        machines.forEachRemoteDaemon { daemon in
            if let session = daemon.store.registryID { bySession[session, default: []].append(daemon) }
        }
        return bySession
    }

    /// The sidebar workspace id a ref names, or nil.
    public func workspaceID(for ref: LayoutItemRef) -> String? { workspace(for: ref)?.0.id }

    /// The workspace a click on a ref selects: the qualified ref's, else a
    /// bare id from an older prototype layout.
    public func activationID(for ref: LayoutItemRef) -> String? {
        workspaceID(for: ref) ?? (Self.split(ref.value) == nil ? ref.value : nil)
    }

    /// Whether the workspace a layout ref `value` names belongs to a window
    /// other than `windowID` (open or closed): that window's band leaves it
    /// out (`SidebarLayoutDocument.scopedToWindow`). A closed workspace or
    /// another device's belongs to no window here and stays.
    public func ownedElsewhere(_ value: String, window windowID: String, registry: WindowRegistry) -> Bool {
        guard let id = workspaceID(for: .workspace(value)), let owner = registry.owner(of: id) else { return false }
        return owner != windowID && !registry.isGuest(id, in: windowID) // a shared space's workspace is listed here too
    }

    /// Whether a window other than `windowID` lists the open workspace a document ref names
    /// (`SidebarDocDrag.listedElsewhere`): not while its close runs, nor before a window owns it.
    /// Resolves each ref directly via `DaemonStore.workspace(resourceID:)` in O(1) without walking
    /// every workspace; when remotes exist, the remote session map is built lazily once.
    public func listedElsewhere(window windowID: String, registry: WindowRegistryStore) -> (SidebarDocWorkspaceRef) -> Bool {
        var remotesBySession: [String: [DaemonService]]?
        let refs = self
        return { ref in
            guard let id = refs.workspace(session: ref.sessionID, resource: ResourceID(rawValue: ref.workspaceID),
                                          remotesBySession: &remotesBySession)?.0.id,
                  !ClosingWorkspaces.shared.ids.contains(id),
                  let owner = registry.value.owner(of: id) else { return false }
            return owner != windowID && !registry.value.isGuest(id, in: windowID)
        }
    }

    /// Sidebar ids of the workspaces the top region shows in `room` (tiles
    /// and top rows), which the workspace list leaves out.
    public func topWorkspaceIDs(in layout: SidebarLayoutDocument, room: String?) -> Set<String> {
        let values = layout.topValues(kind: LayoutItemRef.workspaceKind, room: room)
        guard !values.isEmpty else { return [] }
        if values.count == 1, let only = values.first {
            return workspaceID(for: .workspace(only)).map { [$0] } ?? []
        }
        var remotesBySession: [String: [DaemonService]]?
        var ids: Set<String> = []
        ids.reserveCapacity(values.count)
        for value in values {
            guard let (session, resource) = Self.split(value),
                  let workspace = workspace(session: session, resource: ResourceID(rawValue: resource),
                                            remotesBySession: &remotesBySession)?.0 else { continue }
            ids.insert(workspace.id)
        }
        return ids
    }
}
