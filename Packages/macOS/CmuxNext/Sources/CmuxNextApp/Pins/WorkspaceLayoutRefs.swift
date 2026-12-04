import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextLayout
import CmuxNextSidebar

/// The one place that converts between a sidebar workspace id
/// (`WorkspaceModel.id`, the durable key) and the layout's workspace ref,
/// the qualified public id `<session>:ws_…` (spec sidebar-sections.md 4,
/// PINNED-ITEMS-END-TO-END amendment 1). Writing refs (pin, Add to Top,
/// drag), resolving them (item info, activation, the list projection) and
/// the legacy pin migration all go through it.
@MainActor
struct WorkspaceLayoutRefs {
    let machines: MachineRegistry
    private let sessions: DaemonSessionIndex // one value per pass: its session map is built once (`DaemonSessionIndex`)
    init(machines: MachineRegistry) { (self.machines, sessions) = (machines, DaemonSessionIndex { machines.daemons }) }

    /// `<session>:<ws_…>`.
    nonisolated static func qualified(session: String, resource: String) -> String { "\(session):\(resource)" }

    /// The session and resource of a qualified value; nil without a colon.
    nonisolated static func split(_ value: String) -> (session: String, resource: String)? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let session = String(value[..<colon]), resource = String(value[value.index(after: colon)...])
        return session.isEmpty || resource.isEmpty ? nil : (session, resource)
    }

    /// The layout ref of a workspace, or nil when its daemon has no session id or the workspace no
    /// resource id (such a workspace cannot be referenced across devices).
    func ref(for workspace: WorkspaceModel, on daemon: DaemonService) -> LayoutItemRef? {
        guard let session = daemon.store.registryID, let resource = workspace.resourceID?.rawValue else { return nil }
        return .workspace(Self.qualified(session: session, resource: resource))
    }

    /// The layout ref of sidebar workspace `id`.
    func ref(forWorkspace id: String) -> LayoutItemRef? {
        machines.workspace(id: id).flatMap { ref(for: $0.0, on: $0.1) }
    }

    /// The open workspace a ref names, or nil (closed, another device's session, or not a workspace ref). O(1): the
    /// pass's session map and the store's index (a sidebar pass asks once per row); a caller hears only that id's changes.
    func workspace(for ref: LayoutItemRef) -> (WorkspaceModel, DaemonService)? {
        guard ref.kind == LayoutItemRef.workspaceKind, let (session, resource) = Self.split(ref.value) else { return nil }
        for daemon in sessions.daemons(session: session) {
            if let workspace = daemon.store.listedWorkspace(resourceID: ResourceID(rawValue: resource)) { return (workspace, daemon) }
        }
        return nil
    }

    /// The sidebar workspace id a ref names, or nil.
    func workspaceID(for ref: LayoutItemRef) -> String? { workspace(for: ref)?.0.id }

    /// The workspace a click on a ref selects: the qualified ref's, else a
    /// bare id from an older prototype layout.
    func activationID(for ref: LayoutItemRef) -> String? {
        workspaceID(for: ref) ?? (Self.split(ref.value) == nil ? ref.value : nil)
    }

    /// Whether the workspace a layout ref `value` names belongs to a window
    /// other than `windowID` (open or closed): that window's band leaves it
    /// out (`SidebarLayoutDocument.scopedToWindow`). A closed workspace or
    /// another device's belongs to no window here and stays.
    func ownedElsewhere(_ value: String, window windowID: String, registry: WindowRegistry) -> Bool {
        guard let id = workspaceID(for: .workspace(value)), let owner = registry.owner(of: id) else { return false }
        return owner != windowID && !registry.isGuest(id, in: windowID) // a shared space's workspace is listed here too
    }

    /// Whether a window other than `windowID` lists the open workspace a document ref names
    /// (`SidebarDocDrag.listedElsewhere`): not while its close runs, nor before a window owns it. Ownership and
    /// closes are read at the call; the ref to id index is built once, at the first call (O(1) per member after it).
    func listedElsewhere(window windowID: String, registry: WindowRegistryStore) -> (SidebarDocWorkspaceRef) -> Bool {
        var index: [SidebarDocWorkspaceRef: String]?
        let machines = machines
        return { ref in
            let ids = index ?? Dictionary(machines.daemons.flatMap { daemon in
                daemon.store.workspaces.compactMap { w in SidebarDocSections.ref(of: w, session: daemon.store.registryID).map { ($0, w.id) } }
            }, uniquingKeysWith: { first, _ in first })
            index = ids
            guard let id = ids[ref], !ClosingWorkspaces.shared.ids.contains(id), let owner = registry.value.owner(of: id) else { return false }
            return owner != windowID && !registry.value.isGuest(id, in: windowID)
        }
    }

    /// Sidebar ids of the workspaces the top region shows in `room` (tiles
    /// and top rows), which the workspace list leaves out.
    func topWorkspaceIDs(in layout: SidebarLayoutDocument, room: String?) -> Set<String> {
        let values = layout.topValues(kind: LayoutItemRef.workspaceKind, room: room)
        guard !values.isEmpty else { return [] }
        return Set(values.compactMap { workspaceID(for: .workspace($0)) })
    }
}
