import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextSidebar
public import Foundation

/// The sidebar document (sidebar-v2, `sidebar-doc-v1`) over the machines' daemon stores: the workspace refs it places,
/// the item of a sidebar workspace, the drag half and the move intents, and the store's live follow. The app hands its
/// machine registry in as reads (moved from CmuxNextApp's SidebarDocWiring, SW14). Nothing here runs without the
/// document: every entry point checks the store first.
@MainActor
public struct SidebarDocMachines {
    private let document: @MainActor () -> SidebarDocStore?
    private let stores: @MainActor () -> [DaemonStore]
    private let machine: @MainActor (String) -> DaemonStore?

    /// `document`: the app's own document store (nil before it starts); `stores`: every machine's store, the local one
    /// first; `machine`: the store of a machine id.
    public init(document: @escaping @MainActor () -> SidebarDocStore?, stores: @escaping @MainActor () -> [DaemonStore],
                machine: @escaping @MainActor (String) -> DaemonStore?) {
        self.document = document
        self.stores = stores
        self.machine = machine
    }

    /// Every live workspace's document ref.
    public func liveRefs() -> [SidebarDocWorkspaceRef] {
        stores().flatMap { store in store.workspaces.compactMap { SidebarDocSections.ref(of: $0, session: store.registryID) } }
    }

    /// The workspace `id` and the store holding it (the local store first).
    private func workspace(id: String) -> (WorkspaceModel, DaemonStore)? { Self.workspace(id: id, in: stores()) }
    private static func workspace(id: String, in stores: [DaemonStore]) -> (WorkspaceModel, DaemonStore)? {
        stores.lazy.compactMap { store in store.workspace(id: id).map { ($0, store) } }.first
    }

    /// The confirmed document item that places sidebar workspace `id`. A workspace only a pending change places (its
    /// adopt still on the way) has none: a later change names it by its adopt again (`adoptRef`), so it does not depend
    /// on the earlier change reaching the daemon first (a pin, an archive, a drag or a reorder right after Cmd-N).
    public func item(workspace id: String) -> String? { item(workspace: id, in: stores()) }
    private func item(workspace id: String, in stores: [DaemonStore]) -> String? {
        guard let store = document(), let (workspace, daemon) = Self.workspace(id: id, in: stores),
              let ref = SidebarDocSections.ref(of: workspace, session: daemon.registryID),
              let item = store.shown?.items[ref], store.records.items[item] != nil else { return nil }
        return item
    }

    /// The drag half while the document is active.
    public func drag() -> SidebarDocDrag? {
        guard let store = document(), store.isActive, store.shown != nil else { return nil }
        // The machines' stores once per drag half, not once per row: a pass asks every row's item (`markingDocMarks`),
        // and each ask rebuilt every machine's list (40 of 356 main-thread samples on Leo's 649-machine NIGHTLY, 2026-11-29).
        let stores = stores()
        return SidebarDocDrag(document: store, item: { key in
            switch key {
            case .workspace(let id): item(workspace: id.rawValue, in: stores)
            case .group(let group): group.rawValue
            default: nil
            }
        }, section: { id in
            switch id {
            case .pinned, .custom: SidebarDocStore.pinnedSection // SidebarDocDrag answers .custom itself
            case .machine(let machine): self.machine(machine.rawValue)?.registryID.flatMap { store.shown?.machineSections[$0] }
            }
        }, begin: { store.acceptance(dragging: $0) }, drop: { store.move($0, to: $1, title: SidebarDocStore.moveTitle) }, adoptRef: { id in
            guard let (workspace, daemon) = Self.workspace(id: id.rawValue, in: stores), let ref = SidebarDocSections.ref(of: workspace, session: daemon.registryID) else { return nil }
            return ["session_id": ref.sessionID, "workspace_id": ref.workspaceID, "workspace_key": workspace.key?.rawValue ?? workspace.id]
        })
    }

    /// Sends a move intent as one document move. False: not a move, or the
    /// document is not active (the older path handles it).
    public func handle(_ intent: SidebarIntent, model: SidebarModel, pinTitle: String, unpinTitle: String, undoable: Bool = true,
                       onShownPatched: (@MainActor () -> Void)? = nil) -> Bool {
        guard let store = document(), let drag = drag() else { return false }
        let before = store.shownChanges
        let handled = store.handle(intent, model: model, drag: drag, pinTitle: pinTitle, unpinTitle: unpinTitle, undoable: undoable)
        if handled, store.shownChanges != before { onShownPatched?() }
        return handled
    }

    /// Places ids at the list position in the document in the same turn as their create.
    /// False leaves the older reorder path in charge when the document is inactive.
    public func place(_ ids: [WorkspaceID], at position: DropPosition, model: SidebarModel) -> Bool {
        guard let store = document(), let drag = drag(),
              store.handle(.reorder(ids, to: position), model: model, drag: drag,
                           pinTitle: SidebarDocStore.moveTitle, unpinTitle: SidebarDocStore.moveTitle, undoable: false)
        else { return false }
        // The reducer mirror is updated synchronously, but the normal Observation stream redraws one actor hop later.
        // Rebuild now so a just-adopted workspace cannot render in the document's unplaced tail first.
        store.reshow(live: liveRefs())
        return true
    }

    /// Moves `workspace` to index 0 of its sidebar document container (its group, or its machine section when loose)
    /// for an automatic notification move: never pushes onto user Undo, never shows refusal toasts, unarchives an
    /// archived workspace (and any archived ancestor group) before moving so `archived_side` cannot clamp it to the
    /// bottom, and refreshes `store.shown` synchronously so back-to-back notifications stack in exact arrival order.
    /// Works across spaces and windows without depending on one window's filtered `SidebarModel.sections`.
    @discardableResult
    public func moveToTop(workspace: WorkspaceModel, session: String?) -> Bool {
        guard let store = document(), store.isActive, let shown = store.shown,
              let ref = SidebarDocSections.ref(of: workspace, session: session) else { return false }
        let adoptRef: [String: String] = [
            "session_id": ref.sessionID,
            "workspace_id": ref.workspaceID,
            "workspace_key": workspace.key?.rawValue ?? workspace.id,
        ]
        let defaultSection = shown.machineSections[ref.sessionID] ?? (SidebarDocStore.machineSectionPrefix + ref.sessionID)
        let records = store.shownRecords
        let itemID = shown.items[ref]
        if let itemID {
            // Pinned workspaces, pinned-in-group members, and workspaces placed as top/custom band tiles stay put.
            if shown.pinnedInGroup.contains(itemID) || records.isPinned(item: itemID)
                || shown.layout.sections.contains(where: { $0.items.contains { $0.id.rawValue == itemID } }) {
                return false
            }
        } else if workspace.pinned {
            return false
        }

        let targetItem: String
        let target: SidebarDocTarget
        let needsAdopt: Bool
        let needsUnarchive: Bool
        if let itemID {
            targetItem = itemID
            needsAdopt = store.records.items[itemID] == nil
            needsUnarchive = shown.archived.contains(itemID) || records.isArchived(item: itemID)
            let machineNodes = shown.machines[ref.sessionID] ?? []
            if let group = Self.groupContaining(itemID, in: shown.bandGroups)
                ?? Self.groupContaining(itemID, in: machineNodes) {
                let firstUnpinned = group.memberItems.first { !shown.pinnedInGroup.contains($0) }
                if !needsUnarchive, firstUnpinned == itemID { return false }
                let section = group.section.isEmpty ? (records.items[itemID]?.section ?? defaultSection) : group.section
                target = SidebarDocTarget(section: section, parent: group.id, index: 0)
            } else {
                if !needsUnarchive, case let .workspace(_, firstItem)? = machineNodes.first, firstItem == itemID {
                    return false
                }
                let section = shown.machineSections[ref.sessionID] ?? records.items[itemID]?.section ?? defaultSection
                target = SidebarDocTarget(section: section, parent: records.items[itemID]?.parent, index: 0)
            }
        } else {
            targetItem = SidebarDocStore.adoptedID(ref)
            needsAdopt = true
            needsUnarchive = false
            target = SidebarDocTarget(section: defaultSection, index: 0)
        }

        var ops: [[String: Any]] = []
        if needsAdopt { ops.append(["op": "adopt", "refs": [adoptRef]]) }
        if needsUnarchive { ops.append(["op": "unarchive", "items": [targetItem]]) }
        ops.append(["op": "move", "items": [targetItem], "to": target.jsonObject])
        let beforeVersion = store.version
        store.automatically {
            store.send(ops: ops, title: SidebarDocStore.moveTitle, undoable: false)
        }
        guard store.version != beforeVersion else { return false }
        store.reshow(live: liveRefs())
        return true
    }

    private static func groupContaining(_ itemID: String, in groups: [SidebarDocProjection.Group]) -> SidebarDocProjection.Group? {
        groups.first { $0.memberItems.contains(itemID) }
    }

    private static func groupContaining(_ itemID: String, in nodes: [SidebarDocProjection.Node]) -> SidebarDocProjection.Group? {
        nodes.lazy.compactMap { node -> SidebarDocProjection.Group? in
            guard case let .group(group) = node, group.memberItems.contains(itemID) else { return nil }
            return group
        }.first
    }

    /// Keeps `store` current: it refreshes when the home daemon connects or starts serving the document, and it shows
    /// the live workspaces (`connectedRemotes`: the sessions of the connected remote machines) after each document or
    /// live-set change; `shown` gets the band layout it shows.
    public func follow(_ store: SidebarDocStore, connected: @escaping @MainActor () -> Bool, serves: @escaping @MainActor () -> Bool,
                       connectedRemotes: @escaping @MainActor () -> Set<String>, shown: @escaping @MainActor (SidebarLayoutDocument?) -> Void) {
        // task-owner: the app's services (live for the app); event-driven (Observation)
        Task { for await _ in ObservationStream({ (connected(), serves()) }) { store.refresh() } }
        // task-owner: the app's services; one view call per document or live-set change, made off the main actor
        Task {
            // A trigger: a document change (`version`) with the same live set still redraws the bands.
            for await live in ObservationStream({ () -> ObservationTrigger<[SidebarDocWorkspaceRef]> in
                _ = (store.version, store.isActive)
                return ObservationTrigger(liveRefs())
            }) {
                await store.showOffMain(live: live.value, connectedRemotes: connectedRemotes())
                shown(store.shown?.layout)
            }
        }
    }

    /// Draws the sidebar document the daemon's launch snapshot saved (`data`, `LaunchSnapshot.sidebarDoc`) now, in the
    /// turn the first window's sidebar seeds, so the Pinned band is in its first frame rather than after the daemon's
    /// `sidebar.get` (10.5 s after an update on a 41 GB registry, Lawrence 2026-10-29). `shown` gets its band layout.
    /// The daemon's first load replaces it; a daemon that connects without the document (`serves` false) drops it.
    public func showLaunchSnapshot(_ data: Data, in store: SidebarDocStore, connected: @escaping @MainActor () -> Bool,
                                   serves: @escaping @MainActor () -> Bool, shown: @MainActor (SidebarLayoutDocument?) -> Void) {
        guard store.loadProvisional(data) else { return }
        store.show(live: liveRefs())
        shown(store.shown?.layout)
        // task-owner: the app's services; ends at the first connection (event-driven, Observation)
        Task { [weak store] in
            for await isConnected in ObservationStream({ connected() }) where isConnected {
                if !serves() { store?.dropProvisional() }
                return
            }
        }
    }

    /// Link rows draw the favicon at their item's icon address. An open tab's favicon address can change while its image
    /// is cached already (no favicon `revision`): this watches the addresses too (`byOrigin`, one origin -> favicon table:
    /// ``OpenTabFavicons/byOrigin``, a cell its per-workspace observations write only when it changed, never a walk of the
    /// tabs) and stores them on the link items; `faviconKey` is a page's origin key. Rows are told to draw again
    /// (`itemFaviconsChanged`) only when an image, the document or an address changed.
    public static func followFavicons(_ store: SidebarDocStore, revision: @escaping @MainActor () -> Int?,
                                      byOrigin: @escaping @MainActor () -> [String: String], faviconKey: @escaping (URL) -> String?) {
        // task-owner: the app's services (live for the app); event-driven (Observation)
        Task {
            var last: (images: Int?, version: UInt64, origins: [String: String])?
            for await (images, version, origins) in ObservationStream({ (revision(), store.version, byOrigin()) }) {
                guard last.map({ $0.images != images || $0.version != version || $0.origins != origins }) ?? true else { continue }
                let moved = last.map { $0.origins != origins || $0.version != version } ?? true
                last = (images, version, origins)
                NotificationCenter.default.post(name: SidebarModel.itemFaviconsChanged, object: nil)
                guard moved else { continue } // a new image only: the stored addresses stay
                store.storeIconURLs { page in URL(string: page).flatMap(faviconKey).flatMap { origins[$0] } }
            }
        }
    }
}

extension SidebarDocSections {
    /// Every workspace of `store` in the document's order (window membership order), whatever its room; nil off the
    /// document path.
    public func orderedIDs(of store: DaemonStore, unplacedOrder: ([WorkspaceModel]) -> [WorkspaceModel] = { $0 }) -> [String]? {
        guard let doc = document(), doc.isActive, let shown = doc.shown, let session = store.registryID else { return nil }
        let listed = sections(shown, session: session, workspaces: store.workspaces, unplacedOrder: unplacedOrder).flatMap(\.workspaces).map(\.id)
        let seen = Set(listed)
        return listed + store.workspaces.map(\.id).filter { !seen.contains($0) }
    }
}
