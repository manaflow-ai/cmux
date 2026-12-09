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

/// Lazy per-pass map from `DaemonStore.registryID` to remote daemons; the dictionary is built
/// only when a lookup misses `local` and a remote machine exists. Create a fresh ``WorkspaceLayoutRefs``
/// per pass so machines that connect later are seen on the next pass.
@MainActor
private final class RemoteSessionIndex {
    private var bySession: [String: [DaemonService]]?

    func daemons(session: String, machines: any WorkspaceRefMachines) -> [DaemonService] {
        if let bySession { return bySession[session] ?? [] }
        var map: [String: [DaemonService]] = [:]
        machines.forEachRemoteDaemon { daemon in
            if let id = daemon.store.registryID { map[id, default: []].append(daemon) }
        }
        bySession = map
        return map[session] ?? []
    }
}

/// The one place that converts between a sidebar workspace id
/// (`WorkspaceModel.id`, the durable key) and the layout's workspace ref,
/// the qualified public id `<session>:ws_…` (spec sidebar-sections.md 4,
/// PINNED-ITEMS-END-TO-END amendment 1). Writing refs (pin, Add to Top,
/// drag), resolving them (item info, activation, the list projection) and
/// the legacy pin migration all go through it.
///
/// Create one value per pass when resolving many refs: its remote session map is
/// built lazily once and shared by copies made within that pass.
@MainActor
public struct WorkspaceLayoutRefs {
    public let machines: any WorkspaceRefMachines
    private let remoteSessions = RemoteSessionIndex()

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
    /// `local` first so the common single-Mac path skips building the map and touches no remote stores.
    /// Remote lookups share this value's lazily built ``RemoteSessionIndex`` for the pass.
    private func workspace(session: String, resource: ResourceID) -> (WorkspaceModel, DaemonService)? {
        if machines.local.store.registryID == session,
           let workspace = machines.local.store.workspace(resourceID: resource) {
            return (workspace, machines.local)
        }
        guard machines.firstRemote(where: { _ in true }) != nil else { return nil }
        for daemon in remoteSessions.daemons(session: session, machines: machines) {
            if let workspace = daemon.store.workspace(resourceID: resource) { return (workspace, daemon) }
        }
        return nil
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
        let refs = self
        return { ref in
            guard let id = refs.workspace(session: ref.sessionID, resource: ResourceID(rawValue: ref.workspaceID))?.0.id,
                  !ClosingWorkspaces.shared.ids.contains(id),
                  let owner = registry.value.owner(of: id) else { return false }
            return owner != windowID && !registry.value.isGuest(id, in: windowID)
        }
    }

    /// Sidebar ids of the workspaces rendered in top-region **blocks** in `room` (which the
    /// workspace list leaves out). Sections whose `SidebarPinnedState.workspaceRenderMode` is
    /// `.unifiedListRows` (`sec_pinned` on the sidebar document) stay in the list.
    public func topWorkspaceIDs(in layout: SidebarLayoutDocument, room: String?, usesDocument: Bool = false) -> Set<String> {
        let values = layout.blockRenderedTopValues(kind: LayoutItemRef.workspaceKind, room: room, usesDocument: usesDocument)
        guard !values.isEmpty else { return [] }
        if values.count == 1, let only = values.first {
            return workspaceID(for: .workspace(only)).map { [$0] } ?? []
        }
        var ids: Set<String> = []
        ids.reserveCapacity(values.count)
        for value in values {
            guard let (session, resource) = Self.split(value),
                  let workspace = workspace(session: session, resource: ResourceID(rawValue: resource))?.0 else { continue }
            ids.insert(workspace.id)
        }
        return ids
    }
}
