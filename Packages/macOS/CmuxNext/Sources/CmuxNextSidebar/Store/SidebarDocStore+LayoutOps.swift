public import Foundation

/// Band edits (`SidebarLayoutOp`: the section and item actions of menus,
/// the palette, the CLI and a section header drag) as document ops while
/// the document is active. With `sidebar-doc-v1` the bands are document
/// sections, so their edits go to the document (one `sidebar.apply`, one
/// undo step), never to the older `sidebar_layout` owner: the older owner
/// would confirm a change the document never sees, and it would vanish.
/// A workspace lives in one place: adding it to a section moves its item
/// there (or adopts it there), and removing it from a band unpins it.
extension SidebarDocStore {
    /// Why a band edit has no document op.
    public enum LayoutOpGap: Error, Hashable, Sendable {
        /// An edit the document has no op for (a non-workspace item into the workspace list).
        case unsupported
        /// The workspace list stands for the machine sections: it cannot move, be removed, be renamed or be scoped to a space.
        case workspaceList
        case unknownItem
        /// An edit the layout's own rules refuse (an app section without a valid contribution or with
        /// items, a second workspace list), as the older layout owner refuses it.
        case rejected(SidebarLayoutReject)
    }

    /// The document ops of `ops`, in order, planned over `layout` (the
    /// bands as shown). Anchors follow the earlier ops of the same list,
    /// so several adds at consecutive indexes keep their order.
    public func docOps(for ops: [SidebarLayoutOp], layout: SidebarLayoutDocument) throws(LayoutOpGap) -> [[String: Any]] {
        try LayoutOpPlanner(records: drawnRecords, confirmed: settledRecords, shown: shown, layout: layout, room: newItemRoom())
            .ops(for: ops)
    }

    /// The `item.update` ops that store the acting window's space `room` on `items` moving into `section`: a link,
    /// tab or app in Pinned draws only in its space (`extra.room`), and one with none stored reads as the default
    /// space's (spaces.md), so a move into Pinned from another band stores it in the same change, as `item.add` does.
    /// Only a link, tab or app stores one (`SidebarDocBody.belongsToASpace`); nor does a move into another band,
    /// one with no space, or an item `records` does not confirm yet (the daemon would refuse the whole change).
    static func roomOps(moving items: [String], into section: String, room: String?, records: SidebarDocRecords) -> [[String: Any]] {
        guard section == pinnedSection, let room else { return [] }
        return items.compactMap { id -> [String: Any]? in
            guard let record = records.items[id], record.body.belongsToASpace,
                  (record.room ?? SidebarDocItem.defaultRoom) != room else { return nil }
            return ["op": "item.update", "id": id, "patch": ["room": room]]
        }
    }

    /// Group `group` (a personal group id or a document group item) moved to space `room` (Move Group to Space): its
    /// stored space follows, so it stays in `room` once no workspace of it lists there (an empty group lists only in its
    /// own space), and so does each group under it that stored the old space (`groupSpaceOps`). `from`: the space the
    /// group stored before the move began (`groupRoom`), for a caller that changes it first (a personal group's own
    /// update, which syncs into the document): nil reads it now.
    public func moveGroup(_ group: String, toSpace room: String, from: String? = nil) {
        let id = item(group: GroupID(group))
        let ops = Self.groupSpaceOps(id, toSpace: room, stored: from ?? records.items[id]?.room, records: records)
        if !ops.isEmpty { send(ops: ops, title: Self.moveTitle, undoable: false) }
    }

    /// The space group `group` stores now (nil: none, or not a document group).
    public func groupRoom(_ group: String) -> String? { records.items[item(group: GroupID(group))]?.room }

    /// The ops of `moveGroup` for document group `id`: it and the groups nested under it that stored its old space
    /// `old` take `room`. A nested group lists with its parent anyway (`Group.followsParent`); this keeps what it
    /// stores right for when it leaves the parent. One storing another space, or none, keeps it.
    /// A link, tab or app under it that stored the old space takes `room` too (`item.update`; one moved into Pinned
    /// stores the acting space, `roomOps`). A member storing its group's space draws only in that space
    /// (`Group.Listed.lists(inRoom:groupRoom:spaces:)`), so it moves with its group (#31378). One storing none, or
    /// another space, keeps what it stores.
    static func groupSpaceOps(_ id: String, toSpace room: String, stored old: String?, records: SidebarDocRecords) -> [[String: Any]] {
        guard let group = records.items[id], case .group = group.body else { return [] }
        var children: [String: [SidebarDocItem]] = [:]
        for item in records.items.values { if let parent = item.parent { children[parent, default: []].append(item) } }
        var moving = group.room == room ? [] : [id]
        var members: [String] = []
        let oldRoom = old ?? SidebarDocItem.defaultRoom
        var seen: Set<String> = [id]
        var queue = [id]
        while let at = queue.popLast() {
            for child in children[at] ?? [] where seen.insert(child.id).inserted {
                guard case .group = child.body else {
                    if child.body.belongsToASpace, child.room == oldRoom, oldRoom != room { members.append(child.id) }
                    continue
                }
                queue.append(child.id)
                if let old, child.room == old, old != room { moving.append(child.id) }
            }
        }
        return moving.sorted().map { ["op": "group.update", "id": $0, "patch": ["profile": room]] }
            + members.sorted().map { ["op": "item.update", "id": $0, "patch": ["room": room]] }
    }

    /// Sends `ops` as one document change titled `title`. Throws when an op
    /// has no document form (`LayoutOpGap`, nothing is sent) or the change is
    /// refused at once (`SidebarDocSendRefusal`).
    public func send(layout ops: [SidebarLayoutOp], over layout: SidebarLayoutDocument, title: String, undoable: Bool) throws {
        let docOps = try docOps(for: ops, layout: layout)
        guard !docOps.isEmpty else { return }
        try sendChecked(ops: docOps, title: title, undoable: undoable)
    }
}

/// Plans document ops for band edits. The rules (which document ops each band edit becomes, and the anchors that
/// follow the earlier ops of one list) are Rust's (`sidebar_layout_ops`, cmux-layout-reducer); this sends the
/// records, the bands as shown and the ops.
@MainActor
private struct LayoutOpPlanner {
    /// The records as drawn: a pending Chief too (it moves and comes off before its echo).
    let records: SidebarDocRecords
    /// The confirmed records: an edit of an item's own fields waits for its echo (a pending Chief's record is only its row).
    let confirmed: SidebarDocRecords
    let shown: SidebarDocProjection?
    let layout: SidebarLayoutDocument
    /// The space a Pinned item is made in or moved into Pinned in (`SidebarDocStore.newItemRoom`).
    let room: String?
    typealias Gap = SidebarDocStore.LayoutOpGap

    init(records: SidebarDocRecords, confirmed: SidebarDocRecords, shown: SidebarDocProjection?, layout: SidebarLayoutDocument,
         room: String? = nil) {
        self.room = room
        self.records = records
        self.confirmed = confirmed
        self.shown = shown
        self.layout = layout
    }

    /// The document ops of `ops`, in order.
    func ops(for ops: [SidebarLayoutOp]) throws(Gap) -> [[String: Any]] {
        guard !ops.isEmpty else { return [] }
        var itemRooms: [String: String] = [:]
        for op in ops {
            switch op {
            case let .itemAdd(item, _, _): if let room = item.room { itemRooms[item.id.rawValue] = room }
            case let .sectionAdd(section, _):
                for item in section.items { if let room = item.room { itemRooms[item.id.rawValue] = room } }
            default: break
            }
        }
        let request = Request(ops: ops, layout: layout.sections.map(Band.init), records: Records(records),
                              confirmed: Records(confirmed), shown: shown.map(Shown.init), room: room, itemRooms: itemRooms)
        guard let data = try? JSONEncoder().encode(request),
              let bytes = RustSidebarClient.reply("sidebar_layout_ops", json: data),
              let reply = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw .unsupported }
        if let gap = reply["gap"] { throw Self.gap(gap) }
        return reply["ops"] as? [[String: Any]] ?? []
    }

    /// `Gap`'s wire: a name, or `{"rejected": reason}`.
    private static func gap(_ wire: Any) -> Gap {
        switch wire as? String {
        case "workspace_list": return .workspaceList
        case "unknown_item": return .unknownItem
        case .some: return .unsupported
        case nil:
            let reason = (wire as? [String: Any])?["rejected"] as? String
            return reason.flatMap(SidebarLayoutReject.init(rawValue:)).map(Gap.rejected) ?? .unsupported
        }
    }

    private struct Request: Encodable {
        let ops: [SidebarLayoutOp]
        let layout: [Band]
        let records: Records
        let confirmed: Records
        let shown: Shown?
        let room: String?
        let itemRooms: [String: String]

        enum CodingKeys: String, CodingKey {
            case ops, layout, records, confirmed, shown, room
            case itemRooms = "item_rooms"
        }
    }

    private struct Band: Encodable {
        let id: String, region: String, items: [String]
        init(_ section: LayoutSection) {
            id = section.id.rawValue
            region = section.region.rawValue
            items = section.items.map(\.id.rawValue)
        }
    }

    private struct Records: Encodable {
        struct Section: Encodable { let id: String, machine: Bool }
        struct Item: Encodable {
            let id: String, section: String, ref: LayoutItemRef, workspace: Workspace?
            let group: Bool, other: Bool, space: Bool, room: String?
        }

        let sections: [Section]
        let items: [Item]

        /// Items sorted by id, so a lookup by ref (the first match) does not hang on dictionary order.
        init(_ records: SidebarDocRecords) {
            sections = records.sections.values.sorted { $0.id < $1.id }.map { Section(id: $0.id, machine: $0.session != nil) }
            items = records.items.values.sorted { $0.id < $1.id }.map { item in
                var other = false
                if case .other = item.body { other = true }
                return Item(id: item.id, section: item.section, ref: SidebarDocProjection.ref(item.body, id: item.id),
                            workspace: item.body.workspace.map(Workspace.init), group: item.body.isGroup, other: other,
                            space: item.body.belongsToASpace, room: item.room)
            }
        }
    }

    private struct Workspace: Encodable {
        let sessionID: String, workspaceID: String
        init(_ ref: SidebarDocWorkspaceRef) {
            sessionID = ref.sessionID
            workspaceID = ref.workspaceID
        }

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case workspaceID = "workspace_id"
        }
    }

    private struct Shown: Encodable {
        struct Placement: Encodable { let ref: Workspace, item: String }
        let items: [Placement]
        let machineOrder: [String]

        init(_ shown: SidebarDocProjection) {
            items = shown.items.map { Placement(ref: Workspace($0.key), item: $0.value) }
                .sorted { ($0.ref.sessionID, $0.ref.workspaceID) < ($1.ref.sessionID, $1.ref.workspaceID) }
            machineOrder = shown.machineOrder
        }

        enum CodingKeys: String, CodingKey {
            case items
            case machineOrder = "machine_order"
        }
    }
}
