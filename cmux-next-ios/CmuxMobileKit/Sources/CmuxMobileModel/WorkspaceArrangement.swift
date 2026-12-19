import Foundation

/// The Mac's workspace colors (cmux-next `GroupColor`): the palette names its
/// Set Workspace Color… menu offers and `set-workspace-metadata` stores.
public enum WorkspaceColor: String, CaseIterable, Hashable, Sendable {
    case grey, blue, red, yellow, green, pink, purple, cyan, orange

    /// The Mac's menu name ("Grey", "Blue", …).
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// Hue in degrees and relative chroma, as the Mac draws its swatch.
    public var hueAndChroma: (hue: Double, chroma: Double) {
        switch self {
        case .grey: (0, 0)
        case .blue: (214, 1)
        case .red: (4, 1)
        case .yellow: (46, 1)
        case .green: (136, 0.9)
        case .pink: (330, 0.95)
        case .purple: (272, 0.9)
        case .cyan: (186, 0.9)
        case .orange: (24, 1)
        }
    }

    /// A stored color value: a palette name, or nil (`#RRGGBB` colors are not in the menu).
    public init?(stored: String?) {
        guard let stored, let color = WorkspaceColor(rawValue: stored.lowercased()) else { return nil }
        self = color
    }
}

/// What the Mac's sidebar knows about its workspaces beyond the tree: the
/// person's own order (`list-personal`) and their pinned tiles. A Mac with the
/// sidebar document (`sidebar-doc-v1`) draws Pinned from `sidebar.get`; its old
/// `sidebar_layout` store is frozen from then on, so the phone reads the document
/// when it answers and `sidebar_layout.get` (section `sec_pinned`) only on an older
/// Mac. Either may be missing: then the daemon's workspace order and the legacy pin
/// flag count.
public struct SidebarArrangement: Equatable, Sendable {
    /// One personal sidebar row (`list-personal.workspaces[]`).
    public struct Row: Equatable, Sendable {
        public var session: String
        public var key: String
        public var index: Int
        /// Its personal group (`group`), if any.
        public var group: String?

        public init(session: String, key: String, index: Int, group: String? = nil) {
            self.session = session
            self.key = key
            self.index = index
            self.group = group
        }
    }

    /// One pinned workspace: its layout item id and its ref value (`<session>:<ws_…>`). `inGroup`: a
    /// member pinned inside its group (`extra.pinned`, pinning rule 3), not a tile of the Pinned band:
    /// it lists in Pinned in the Mac's order (as `workspace list --pinned` does), but band moves never
    /// anchor on it.
    public struct Pin: Equatable, Sendable {
        public var itemID: String
        public var value: String
        public var inGroup: Bool

        public init(itemID: String, value: String, inGroup: Bool = false) {
            self.itemID = itemID
            self.value = value
            self.inGroup = inGroup
        }
    }

    /// Personal rows of every session (nil: the Mac has no personal order).
    public var rows: [Row]?
    /// Pinned tiles in order (nil: the Mac has no sidebar layout; the legacy flag counts).
    public var pins: [Pin]?
    /// The person's workspace groups (`list-personal.groups`); empty on a Mac without them.
    public var groups: [MacWorkspaceGroup]
    /// Rooms (`list-personal.profiles`) and workspaces pinned to one
    /// (`list-personal.pins`): the room a new group of a workspace goes to.
    public var rooms: [Room]
    public var roomPins: [RoomPin]
    /// The sidebar document's item id of each workspace it places, by ref value
    /// (`<session>:<ws_…>`); nil when the Mac answered no document. Non-nil means
    /// ``pins`` came from the document, which is the only truth for Pinned: the
    /// legacy flag no longer counts, and Pin / Unpin go through `sidebar.pin` /
    /// `sidebar.unpin` with these ids.
    public var documentItems: [String: String]?
    /// The document's machine sections as the Mac's sidebar draws them, by session id: each
    /// workspace's ref value in order, a group's members at the group's place, with the group
    /// they sit in. When the Mac answered a document this is the Workspaces order (its
    /// `list-personal` order is no longer what the Mac draws).
    public var documentRows: [String: [DocumentRow]]?
    /// The document's groups by group id (`itm_g_` dropped): the name, color, fold and room the
    /// Mac's sidebar draws. Nil when the Mac answered no document.
    public var documentGroups: [String: DocumentGroup]?

    /// One group item of the document, the fields the Mac's sidebar draws from it.
    public struct DocumentGroup: Equatable, Sendable {
        public var name: String
        public var color: String?
        public var isCollapsed: Bool
        public var room: String?
        /// Archived on the Mac (`extra.archived`, its own or a parent group's): the Mac draws its
        /// header and every row under it dimmed (plans/cmux-next/archiving-DESIGN.md rule 3).
        public var isArchived: Bool

        public init(name: String, color: String? = nil, isCollapsed: Bool = false, room: String? = nil, isArchived: Bool = false) {
            self.name = name
            self.color = color
            self.isCollapsed = isCollapsed
            self.room = room
            self.isArchived = isArchived
        }
    }

    /// One workspace row of a document machine section, or the place of a group with no
    /// workspace (`value` empty): the Mac draws such a group's header there, and so does the phone.
    public struct DocumentRow: Equatable, Sendable {
        public var value: String
        public var group: String?
        /// Archived on the Mac: the item's own `extra.archived`, or a group above it archived. The
        /// document lists it last among its siblings already; the Mac draws it dimmed.
        public var isArchived: Bool
        /// A group member pinned inside its group (`extra.pinned` on a member,
        /// plans/cmux-next/pinning-DESIGN.md rule 3): it lists first in its group and draws the pin
        /// mark, and it is not in the Pinned band.
        public var isPinnedInGroup: Bool

        public init(value: String, group: String? = nil, isArchived: Bool = false, isPinnedInGroup: Bool = false) {
            self.value = value
            self.group = group
            self.isArchived = isArchived
            self.isPinnedInGroup = isPinnedInGroup
        }
    }

    public init(rows: [Row]? = nil, pins: [Pin]? = nil, groups: [MacWorkspaceGroup] = [], rooms: [Room] = [], roomPins: [RoomPin] = [],
                documentItems: [String: String]? = nil, documentRows: [String: [DocumentRow]]? = nil,
                documentGroups: [String: DocumentGroup]? = nil) {
        self.rows = rows
        self.pins = pins
        self.groups = groups
        self.rooms = rooms
        self.roomPins = roomPins
        self.documentItems = documentItems
        self.documentRows = documentRows
        self.documentGroups = documentGroups
    }

    public static let pinnedSectionID = "sec_pinned"

    /// Parses `list-personal` (`{"ok":true,"data":{"workspaces":[…]}}` or bare data).
    public static func rows(personal reply: [String: Any]) -> [Row]? {
        let data = reply["data"] as? [String: Any] ?? reply
        guard let list = data["workspaces"] as? [[String: Any]] else { return nil }
        return list.compactMap { row in
            guard let session = row["session_id"] as? String, let key = row["workspace_key"] as? String else { return nil }
            return Row(session: session, key: key, index: row["index"] as? Int ?? 0, group: row["group"] as? String)
        }
    }

    /// Parses a `sidebar_layout.get` response (`result` is the layout snapshot).
    public static func pins(layout reply: [String: Any]) -> [Pin]? {
        let snapshot = reply["result"] as? [String: Any] ?? reply
        guard let sections = snapshot["sections"] as? [[String: Any]] else { return nil }
        guard let pinned = sections.first(where: { $0["id"] as? String == pinnedSectionID }) else { return [] }
        return (pinned["items"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String, let ref = item["ref"] as? [String: Any],
                  ref["kind"] as? String == "workspace", let value = ref["value"] as? String else { return nil }
            return Pin(itemID: id, value: value)
        }
    }

    /// Parses a `sidebar.get` response (`result` is `{revision, sections, items}`): the pinned
    /// workspaces as the Mac's `workspace list --pinned` lists them (the Pinned band's top-level
    /// workspaces and every member pinned inside its group, in the document's display order),
    /// every workspace item's id by ref value, each machine section's rows (the Pinned band's
    /// groups that hold its workspaces first) and every group item's look. Nil when the reply is
    /// not a document (an older Mac, or a refusal).
    public static func document(_ reply: [String: Any])
        -> (pins: [Pin], items: [String: String], rows: [String: [DocumentRow]], groups: [String: DocumentGroup])? {
        let doc = reply["result"] as? [String: Any] ?? reply
        guard doc["revision"] != nil, let rows = doc["items"] as? [[String: Any]] else { return nil }
        // Every item once, and each sibling list (section, parent) in the document's order: by order
        // key (fractional-index strings, byte order), then item id, as the daemon's `Doc::list`. An
        // order key only ranks an item among its siblings, so a list is never mixed with another.
        struct Node {
            var id: String
            var section: String
            var parent: String?
            var order: String
            var isGroup: Bool
            var value: String?
            var row: [String: Any]
        }
        var nodes: [String: Node] = [:]
        var lists: [String: [String]] = [:]
        func listKey(_ section: String, _ parent: String?) -> String { "\(section)\u{1F}\(parent ?? "")" }
        for row in rows {
            guard let id = row["id"] as? String, let section = row["section"] as? String,
                  let body = row["body"] as? [String: Any], nodes[id] == nil else { continue }
            var value: String?
            if body["type"] as? String == "workspace", let ref = body["ref"] as? [String: Any],
               let session = ref["session_id"] as? String, let workspace = ref["workspace_id"] as? String {
                value = refValue(registryID: session, resourceID: workspace)
            }
            let parent = row["parent"] as? String
            nodes[id] = Node(id: id, section: section, parent: parent, order: row["order"] as? String ?? "",
                             isGroup: body["type"] as? String == "group", value: value, row: row)
            lists[listKey(section, parent), default: []].append(id)
        }
        for key in lists.keys {
            lists[key]?.sort { a, b in
                let (x, y) = (nodes[a]?.order ?? "", nodes[b]?.order ?? "")
                return x == y ? a.utf8.lexicographicallyPrecedes(b.utf8) : x.utf8.lexicographicallyPrecedes(y.utf8)
            }
        }
        func children(_ section: String, _ parent: String?) -> [Node] {
            (lists[listKey(section, parent)] ?? []).compactMap { nodes[$0] }
        }
        // A group is archived when it or a group above it is (bounded: a cycle is not followed).
        func groupArchived(_ id: String) -> Bool {
            var at: String? = id
            var steps = 0
            while let current = at, steps < 64, let node = nodes[current] {
                if node.isGroup, Self.marked(node.row, Self.archivedKey) { return true }
                at = node.parent
                steps += 1
            }
            return false
        }
        var items: [String: String] = [:]
        var groups: [String: DocumentGroup] = [:]
        for node in nodes.values {
            if let value = node.value { items[value] = node.id }
            if node.isGroup, let body = node.row["body"] as? [String: Any] {
                groups[Self.groupID(item: node.id)] = DocumentGroup(
                    name: body["name"] as? String ?? "", color: body["color"] as? String,
                    isCollapsed: body["collapsed"] as? Bool ?? false, room: body["profile"] as? String,
                    isArchived: groupArchived(node.id))
            }
        }
        // The sections in display order: the reply's list (the daemon sends it in order), then any
        // section only an item names, Pinned first.
        var sectionOrder: [String] = []
        var seenSections: Set<String> = []
        for section in doc["sections"] as? [[String: Any]] ?? [] {
            if let id = section["id"] as? String, seenSections.insert(id).inserted { sectionOrder.append(id) }
        }
        let named = Set(nodes.values.map(\.section)).subtracting(seenSections)
        sectionOrder += named.sorted { ($0 == pinnedSectionID ? 0 : 1, $0) < ($1 == pinnedSectionID ? 0 : 1, $1) }
        // A group's subtree in place, depth first, as the Mac draws it: each workspace with the group
        // it sits in.
        func subtree(_ group: Node, visit: (Node, String) -> Void, depth: Int = 0) {
            guard depth < 16 else { return }
            for child in children(group.section, group.id) {
                if child.isGroup {
                    subtree(child, visit: visit, depth: depth + 1)
                } else {
                    visit(child, Self.groupID(item: group.id))
                }
            }
        }
        // Pinned, as the daemon's `workspace list --pinned` (`state::workspace_sidebar`): a workspace at
        // the top level of the Pinned band, or one pinned inside its group (`extra.pinned`, pinning
        // rule 3) wherever the group sits, in the document's display order. A member of a pinned
        // group is not pinned by that (rule 6): its group is, and it lists under it.
        var pins: [Pin] = []
        var pinned: Set<String> = []
        func pin(_ node: Node) {
            guard let value = node.value, pinned.insert(value).inserted else { return }
            pins.append(Pin(itemID: node.id, value: value, inGroup: node.parent != nil))
        }
        for section in sectionOrder {
            for top in children(section, nil) {
                if top.isGroup {
                    subtree(top) { member, _ in if Self.marked(member.row, Self.pinnedInGroupKey) { pin(member) } }
                } else if section == pinnedSectionID {
                    pin(top)
                }
            }
        }
        // Each machine section's rows, as the Mac draws them under that Mac: the pinned groups of the
        // Pinned band that hold one of its workspaces first (they sit above its section), then its own
        // top-level entries, each group's members (nested groups' too) at the group's place.
        func groupRows(_ group: Node, only session: String?) -> [DocumentRow] {
            var out: [DocumentRow] = []
            subtree(group) { member, groupID in
                guard let value = member.value, session.map({ Self.session(of: value, $0) }) ?? true else { return }
                let archived = Self.marked(member.row, Self.archivedKey) || groupArchived(member.parent ?? group.id)
                out.append(DocumentRow(value: value, group: groupID, isArchived: archived,
                                       isPinnedInGroup: Self.marked(member.row, Self.pinnedInGroupKey) && !archived))
            }
            return out
        }
        var machineRows: [String: [DocumentRow]] = [:]
        let pinnedGroups = children(pinnedSectionID, nil).filter(\.isGroup)
        for section in sectionOrder where section.hasPrefix(machineSectionPrefix) {
            let registry = String(section.dropFirst(machineSectionPrefix.count))
            var out: [DocumentRow] = []
            for group in pinnedGroups { out += groupRows(group, only: registry) }
            for top in children(section, nil) {
                if top.isGroup {
                    let members = groupRows(top, only: nil)
                    // A group with no workspace keeps its place too: an empty row names it.
                    out += members.isEmpty ? [DocumentRow(value: "", group: Self.groupID(item: top.id))] : members
                } else if let value = top.value {
                    out.append(DocumentRow(value: value, isArchived: Self.marked(top.row, Self.archivedKey)))
                }
            }
            // A section with nothing in it reads as no document order for that Mac (its personal order).
            if !out.isEmpty { machineRows[registry] = out }
        }
        return (pins, items, machineRows, groups)
    }

    /// Whether ref `value` (`<session>:<ws_…>`) is of session `registryID`.
    static func session(of value: String, _ registryID: String) -> Bool {
        value.hasPrefix(registryID + ":")
    }

    /// The document item's `extra` key of an archived item (`sidebar_doc::model::ARCHIVED_KEY`).
    static let archivedKey = "archived"
    /// The document item's `extra` key of a member pinned inside its group
    /// (`sidebar_doc::model::PINNED_IN_GROUP_KEY`).
    static let pinnedInGroupKey = "pinned"

    /// Whether a document item row carries `extra.<key> == true`.
    static func marked(_ row: [String: Any], _ key: String) -> Bool {
        (row["extra"] as? [String: Any])?[key] as? Bool == true
    }

    /// A group item's id is the Mac's group id, or it with `itm_g_` before it.
    static func groupID(item: String) -> String {
        item.hasPrefix("itm_g_") ? String(item.dropFirst("itm_g_".count)) : item
    }

    /// The groups as the document places and draws them, for an arrangement whose rows are a
    /// document machine section (`rows(document:...)`: a group's members sit together at the
    /// group's place). Each group placed there gets the slot of its first member
    /// (`topIndex`) and its rank among the placed groups (`index`), so the group rule
    /// (`applyGroups`) yields the document's order exactly instead of the personal
    /// store's approximate `top_index`; the rest go after them, with no slot. The document's
    /// name, color, fold and room win over `list-personal`'s, and a group only the document
    /// has is added, so its members stay grouped.
    /// `places` (``groupPlaces(document:registryID:workspaces:)``) also places the groups with no
    /// workspace here, in the document's order; without it, the groups `rows` places.
    static func documentPlaced(_ groups: [MacWorkspaceGroup], rows: [Row],
                               documentGroups: [String: DocumentGroup]?,
                               places: [(id: String, slot: Int)]? = nil) -> [MacWorkspaceGroup] {
        var firstRow: [String: Int] = [:]
        var placed: [String] = []
        if let places {
            for place in places where firstRow[place.id] == nil {
                firstRow[place.id] = place.slot
                placed.append(place.id)
            }
        } else {
            for row in rows {
                guard let group = row.group, firstRow[group] == nil else { continue }
                firstRow[group] = row.index
                placed.append(group)
            }
        }
        var out = groups
        var known = Set(groups.map(\.id))
        for id in placed where !known.contains(id) {
            guard let look = documentGroups?[id] else { continue }
            out.append(MacWorkspaceGroup(id: id, name: look.name))
            known.insert(id)
        }
        let rank = Dictionary(placed.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for i in out.indices {
            let id = out[i].id
            if let look = documentGroups?[id] {
                out[i].name = look.name
                out[i].color = look.color
                out[i].isCollapsed = look.isCollapsed
                out[i].room = look.room ?? out[i].room
                // Nil unless archived: the Mac's group payload has no such field for a live group.
                out[i].isArchived = look.isArchived ? true : nil
            }
            if let place = rank[id] {
                out[i].index = place
                out[i].topIndex = firstRow[id]
            } else {
                out[i].index = placed.count + i
                out[i].topIndex = nil
            }
        }
        return out
    }

    /// A document machine section's id is this and the session id.
    public static let machineSectionPrefix = "sec_m_"

    /// `documentRows` of session `registryID` as personal rows over `workspaces` (each row's key
    /// is its workspace's daemon key), so the order and group rule reads the document's order.
    static func rows(document: [DocumentRow], registryID: String, workspaces: [Workspace]) -> [Row] {
        let keyByRef = Dictionary(workspaces.compactMap { ws in
            ws.resourceID.map { (refValue(registryID: registryID, resourceID: $0), ws.id) }
        }, uniquingKeysWith: { first, _ in first })
        var out: [Row] = []
        out.reserveCapacity(document.count)
        for row in document {
            guard let key = keyByRef[row.value] else { continue }
            out.append(Row(session: registryID, key: key, index: out.count, group: row.group))
        }
        return out
    }

    /// Session `registryID`'s groups as its machine section `document` draws them: each group once,
    /// in the section's order (one with no workspace too), with its slot, the number of
    /// `workspaces` the section draws before it (as ``rows(document:registryID:workspaces:)``
    /// numbers them, so a group with rows has its first row's index).
    static func groupPlaces(document: [DocumentRow], registryID: String, workspaces: [Workspace]) -> [(id: String, slot: Int)] {
        let refs = Set(workspaces.compactMap { ws in ws.resourceID.map { refValue(registryID: registryID, resourceID: $0) } })
        var places: [(id: String, slot: Int)] = []
        var seen: Set<String> = []
        var drawn = 0
        for row in document {
            if let group = row.group, seen.insert(group).inserted { places.append((group, drawn)) }
            if !row.value.isEmpty, refs.contains(row.value) { drawn += 1 }
        }
        return places
    }

    /// The layout ref value of a workspace of session `registryID`.
    public static func refValue(registryID: String, resourceID: String) -> String { "\(registryID):\(resourceID)" }

    /// Sets each workspace's pin and sidebar place. `workspaces` are in the
    /// daemon's order; `legacyPinned` holds the ids the daemon flags pinned.
    /// Returns the groups of this Mac's sidebar section in its order, each with its place
    /// (`topIndex`: the `sidebarIndex` of the first row it comes before), a group with no
    /// workspace too; empty when the Mac answered no document (its groups' places are then only
    /// the personal store's approximate `top_index`).
    @discardableResult
    public func apply(to workspaces: inout [Workspace], registryID: String?, legacyPinned: Set<String>) -> [MacWorkspaceGroup] {
        // With the document, its Pinned section is the whole truth: a stale legacy flag (one the
        // Mac's unpin no longer clears) must not pin a workspace the Mac shows unpinned. Its machine
        // section is the Workspaces order and groups, as the Mac draws them.
        var arranged = self
        var sectionGroups: [MacWorkspaceGroup] = []
        if let registryID, let document = documentRows?[registryID] {
            let rows = Self.rows(document: document, registryID: registryID, workspaces: workspaces)
            let places = Self.groupPlaces(document: document, registryID: registryID, workspaces: workspaces)
            arranged.rows = rows
            arranged.groups = Self.documentPlaced(groups, rows: rows, documentGroups: documentGroups, places: places)
            let inSection = Set(places.map(\.id))
            sectionGroups = arranged.groups.filter { inSection.contains($0.id) }.sorted { $0.index < $1.index }
        }
        arranged.applyArranged(to: &workspaces, registryID: registryID,
                               legacyPinned: documentItems == nil ? legacyPinned : [])
        Self.applyMarks(to: &workspaces, registryID: registryID, document: registryID.flatMap { documentRows?[$0] })
        return sectionGroups
    }

    /// Sets each workspace's archive mark and pin inside its group from its Mac's document machine
    /// section; both clear without a document (an older Mac has neither).
    static func applyMarks(to workspaces: inout [Workspace], registryID: String?, document: [DocumentRow]?) {
        var marks: [String: (archived: Bool, pinned: Bool)] = [:]
        if let document {
            marks.reserveCapacity(document.count)
            for row in document where !row.value.isEmpty && marks[row.value] == nil {
                marks[row.value] = (row.isArchived, row.isPinnedInGroup)
            }
        }
        for i in workspaces.indices {
            let ref = registryID.flatMap { id in workspaces[i].resourceID.map { refValue(registryID: id, resourceID: $0) } }
            let mark = ref.flatMap { marks[$0] }
            // A row of the Pinned band is pinned there, not in a group.
            let inGroup = (mark?.pinned ?? false) && !workspaces[i].isPinned
            if workspaces[i].isArchived != (mark?.archived ?? false) { workspaces[i].isArchived = mark?.archived ?? false }
            if workspaces[i].isPinnedInGroup != inGroup { workspaces[i].isPinnedInGroup = inGroup }
        }
    }

    private func applyArranged(to workspaces: inout [Workspace], registryID: String?, legacyPinned: Set<String>) {
        let pinIndex: [String: (index: Int, itemID: String, inGroup: Bool)] = Dictionary(
            (pins ?? []).enumerated().map { ($1.value, ($0, $1.itemID, $1.inGroup)) }, uniquingKeysWith: { first, _ in first })
        // Every session's rows in personal order; this session's keys by place.
        let ordered = (rows ?? []).sorted { $0.index < $1.index }
        let place: [String: Int] = Dictionary(
            ordered.enumerated().compactMap { offset, row in row.session == registryID ? (row.key, offset) : nil },
            uniquingKeysWith: { first, _ in first })
        let rowCount = ordered.count
        for i in workspaces.indices {
            let ws = workspaces[i]
            let ref = registryID.flatMap { id in ws.resourceID.map { Self.refValue(registryID: id, resourceID: $0) } }
            if let pins {
                // A flagged workspace the Mac has not turned into its tile yet shows pinned too.
                let pin = ref.flatMap { pinIndex[$0] }
                let flagged = legacyPinned.contains(ws.id)
                // A member pinned in its group is no band tile (`isPinned`); its place among the pins is
                // the Mac's (`pinIndex`), and its mark (`isPinnedInGroup`) comes from `applyMarks`.
                let tile = pin.map { !$0.inGroup } ?? false
                workspaces[i].isPinned = tile || flagged
                workspaces[i].pinIndex = pin?.index ?? (flagged ? pins.count + i : nil)
                workspaces[i].pinItemID = tile ? pin?.itemID : nil
            } else {
                workspaces[i].isPinned = legacyPinned.contains(ws.id)
                workspaces[i].pinIndex = workspaces[i].isPinned ? i : nil
                workspaces[i].pinItemID = nil
            }
            // Rowed workspaces by personal place, then the rest in daemon order (the Mac's `order`).
            workspaces[i].sidebarIndex = rows == nil ? i : (place[ws.id] ?? rowCount + i)
            workspaces[i].group = nil
        }
        if let registryID, rows != nil, !groups.isEmpty { applyGroups(to: &workspaces, registryID: registryID) }
    }

    /// Where Move Up / Down puts `workspace` among `visible` (the Mac's sidebar
    /// order, pinned tiles left out), as the Mac's `movePersonalWorkspace`: the
    /// personal index next to its neighbour. Nil at either end, or when the
    /// neighbour has no personal row.
    public func personalIndex(moving workspace: Workspace, by offset: Int, among visible: [Workspace],
                              registryID: String) -> Int? {
        guard let rows, let position = visible.firstIndex(where: { $0.id == workspace.id }),
              visible.indices.contains(position + offset) else { return nil }
        let anchor = visible[position + offset]
        let order = rows.sorted { $0.index < $1.index }.map { "\($0.session)/\($0.key)" }
            .filter { $0 != "\(registryID)/\(workspace.id)" }
        guard let anchorIndex = order.firstIndex(of: "\(registryID)/\(anchor.id)") else { return nil }
        return offset > 0 ? anchorIndex + 1 : anchorIndex
    }

    /// The personal index that puts `workspace` right before (`after` false) or right after
    /// `anchor` (Move Workspace to Top / to Bottom, each step of Sort Workspaces): the anchor's
    /// place in the person's order without the workspace. Nil when either has no personal row.
    public func personalIndex(placing workspace: Workspace, next anchor: Workspace, after: Bool, registryID: String) -> Int? {
        guard let rows, anchor.id != workspace.id else { return nil }
        let order = rows.sorted { $0.index < $1.index }.map { "\($0.session)/\($0.key)" }
        let without = order.filter { $0 != "\(registryID)/\(workspace.id)" }
        guard let anchorIndex = without.firstIndex(of: "\(registryID)/\(anchor.id)") else { return nil }
        return after ? anchorIndex + 1 : anchorIndex
    }
}

/// Move Workspace to Top / to Bottom: the first or last place of the workspace's own
/// container (its group, else the loose rows), as the Mac's `WorkspaceSlot.top` / `.bottom`.
public enum WorkspaceEdge: String, CaseIterable, Hashable, Sendable {
    case top, bottom

    /// The Mac's titles (`action.palette.moveWorkspaceToTop`, `action.workspace.moveToBottom`;
    /// a grouped row's menu says "of Group", `WorkspaceVerbStrings.moveToTopOfGroup`).
    public func title(grouped: Bool) -> String {
        switch (self, grouped) {
        case (.top, false): "Move Workspace to Top"
        case (.bottom, false): "Move Workspace to Bottom"
        case (.top, true): "Move to Top of Group"
        case (.bottom, true): "Move to Bottom of Group"
        }
    }

    /// The row the workspace goes next to in `order` (its container, in the Mac's order), and
    /// on which side; nil when it is already there.
    public func anchor(of workspace: Workspace, in order: [Workspace]) -> (anchor: Workspace, after: Bool)? {
        guard order.contains(where: { $0.id == workspace.id }) else { return nil }
        switch self {
        case .top:
            guard let first = order.first, first.id != workspace.id else { return nil }
            return (first, false)
        case .bottom:
            guard let last = order.last, last.id != workspace.id else { return nil }
            return (last, true)
        }
    }
}

/// Move Workspace Above… / Below… (the Mac's `workspace.moveAbove` / `moveBelow`): the person
/// picks another row of the workspace's container, and the workspace goes right before or after it.
public enum WorkspaceNeighborMove: String, CaseIterable, Hashable, Sendable {
    case above, below

    /// The Mac's titles.
    public var title: String {
        switch self {
        case .above: "Move Workspace Above…"
        case .below: "Move Workspace Below…"
        }
    }

    public var systemImage: String {
        switch self {
        case .above: "arrow.up.to.line.compact"
        case .below: "arrow.down.to.line.compact"
        }
    }

    /// The rows `workspace` can go next to on this side, in `order` (its container): every other
    /// row except the one it already sits right after (above) or right before (below).
    public func targets(for workspace: Workspace, in order: [Workspace]) -> [Workspace] {
        guard let position = order.firstIndex(where: { $0.id == workspace.id }) else { return [] }
        return order.enumerated().compactMap { index, row in
            guard row.id != workspace.id else { return nil }
            switch self {
            case .above: return index == position + 1 ? nil : row
            case .below: return index == position - 1 ? nil : row
            }
        }
    }

    /// `order` once `workspace` sits on this side of `target`.
    public func reordered(_ workspace: Workspace, next target: Workspace, in order: [Workspace]) -> [Workspace] {
        var rows = order.filter { $0.id != workspace.id }
        guard let at = rows.firstIndex(where: { $0.id == target.id }) else { return order }
        rows.insert(workspace, at: self == .above ? at : at + 1)
        return rows
    }
}

/// Sort Workspaces by Name / Last Used / Directory (the Mac's `WorkspaceSortKey`): every
/// container of one Mac's sidebar (its loose rows, each group's members) sorted in place;
/// pinned rows keep their own order (the Mac's pinned section is not sorted).
public enum WorkspaceSortKey: String, CaseIterable, Hashable, Sendable {
    case name, lastUsed, directory

    /// The Mac's titles (`action.workspace.sortBy…`).
    public var title: String {
        switch self {
        case .name: "Sort Workspaces by Name"
        case .lastUsed: "Sort Workspaces by Last Used"
        case .directory: "Sort Workspaces by Directory"
        }
    }

    /// The short row title inside the phone's Sort folder.
    public var shortTitle: String {
        switch self {
        case .name: "By Name"
        case .lastUsed: "By Last Used"
        case .directory: "By Directory"
        }
    }

    public var systemImage: String {
        switch self {
        case .name: "textformat.abc"
        case .lastUsed: "clock"
        case .directory: "folder"
        }
    }

    /// `workspaces` (one container, in its current order) sorted by this key, as the Mac
    /// sorts: `name` in Finder order; `directory` by folder, then name, rows without one
    /// last; `lastUsed` most recently focused first (the daemon's focus order: a phone can't
    /// see a Mac window's own recency), ties in their current order.
    public func sorted(_ workspaces: [Workspace]) -> [Workspace] {
        let position = Dictionary(workspaces.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        func byName(_ lhs: Workspace, _ rhs: Workspace) -> Bool {
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? position[lhs.id, default: 0] < position[rhs.id, default: 0] : order == .orderedAscending
        }
        switch self {
        case .name:
            return workspaces.sorted(by: byName)
        case .directory:
            return workspaces.sorted { lhs, rhs in
                let (l, r) = (lhs.directory.isEmpty ? nil : lhs.directory, rhs.directory.isEmpty ? nil : rhs.directory)
                switch (l, r) {
                case let (l?, r?) where l != r: return l.localizedStandardCompare(r) == .orderedAscending
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byName(lhs, rhs)
                }
            }
        case .lastUsed:
            return workspaces.sorted { lhs, rhs in
                if lhs.hasActivityTime != rhs.hasActivityTime { return lhs.hasActivityTime }
                if lhs.hasActivityTime, lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
                if lhs.focusOrder != rhs.focusOrder { return lhs.focusOrder > rhs.focusOrder }
                return position[lhs.id, default: 0] < position[rhs.id, default: 0]
            }
        }
    }

    /// The moves that turn `order` (one container) into `sorted`, one row at a time as the Mac
    /// places them: the first row before the container's current first row, each next one right
    /// after the one before it. Rows already in place are not moved.
    public static func steps(from order: [Workspace], to sorted: [Workspace]) -> [(workspace: Workspace, anchor: Workspace, after: Bool)] {
        var current = order
        var steps: [(Workspace, Workspace, Bool)] = []
        for (offset, workspace) in sorted.enumerated() {
            guard let at = current.firstIndex(where: { $0.id == workspace.id }), at != offset else { continue }
            let anchor = offset == 0 ? current[0] : sorted[offset - 1]
            steps.append((workspace, anchor, offset != 0))
            current.remove(at: at)
            current.insert(workspace, at: offset)
        }
        return steps
    }
}

/// Pin, color, order and read marks of workspaces on their Mac (the Mac's
/// sidebar row menu), for a backend that can change them.
@MainActor
public protocol WorkspaceArrangementBackend: AnyObject {
    func canArrange(on macID: String) -> Bool
    /// Pin Workspace / Unpin Workspace.
    func setPinned(_ workspace: Workspace, _ pinned: Bool) async throws
    /// Set Workspace Color… (a palette name) / Reset Workspace Color (nil).
    func setColor(_ workspace: Workspace, _ color: WorkspaceColor?) async throws
    /// Move Workspace Up (-1) / Down (+1) among `visible`, the Mac's sidebar order.
    func move(_ workspace: Workspace, by offset: Int, among visible: [Workspace]) async throws
    /// Mark Workspace as Read (false) / as Unread (true).
    func setUnread(_ workspace: Workspace, _ unread: Bool) async throws
    /// Set Icon… (an SF Symbol name or one emoji) / Remove Icon (nil).
    func setIcon(_ workspace: Workspace, _ icon: String?) async throws
    /// Clear Workspace Name: the display name goes; the workspace's own name shows.
    func clearName(_ workspace: Workspace) async throws
    /// Puts `workspace` right before or after `anchor` in the Mac's sidebar order (Move
    /// Workspace to Top / to Bottom, Sort Workspaces).
    func place(_ workspace: Workspace, next anchor: Workspace, after: Bool) async throws
    /// Whether Pin on a member of a group pins it inside its group (a Mac with the sidebar
    /// document, plans/cmux-next/pinning-DESIGN.md rule 3); else it goes to the Pinned band.
    func pinsInGroup(on macID: String) -> Bool
    /// Whether Archive / Unarchive Workspace can go to the workspace's Mac (its document places it).
    func canArchive(_ workspace: Workspace) -> Bool
    /// Archive Workspace (true) / Unarchive Workspace (false), as the Mac's row menu does
    /// (plans/cmux-next/archiving-DESIGN.md).
    func setArchived(_ workspace: Workspace, _ archived: Bool) async throws
}

extension WorkspaceArrangementBackend {
    public func pinsInGroup(on macID: String) -> Bool { false }
    public func canArchive(_ workspace: Workspace) -> Bool { false }
    public func setArchived(_ workspace: Workspace, _ archived: Bool) async throws {
        throw WorkspaceCreationError("This Mac can't archive workspaces.")
    }
}

/// Workspace icons the phone offers: SF Symbols both the Mac and the phone draw
/// (the Mac stores the symbol name), or one emoji typed by the person.
public enum WorkspaceIcon {
    public static let symbols = ["folder", "terminal", "globe", "star", "flame", "bolt", "hammer", "ladybug",
                                 "book", "sparkles", "leaf", "heart", "cube", "gearshape", "doc.text", "server.rack"]

    /// One emoji (one character with emoji presentation), as the Mac's icon check takes it.
    public static func emoji(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let first = trimmed.unicodeScalars.first,
              first.properties.isEmojiPresentation || (first.properties.isEmoji && trimmed.unicodeScalars.count > 1) else { return nil }
        return trimmed
    }
}

/// Clear All Notifications on a Mac (its notification ledger).
@MainActor
public protocol NotificationClearing: AnyObject {
    func canClearNotifications(on macID: String) -> Bool
    func clearAllNotifications(on macID: String) async throws
    /// Mark All Notifications as Read: every tab the Mac shows unread is read
    /// (`ack-tab-notifications`); returns how many.
    func markAllNotificationsRead(on macID: String) async throws -> Int
    /// Whether Mark All Notifications as Read takes `macID` now (a Mac whose reads wait for it
    /// while it reconnects says yes).
    func canMarkAllNotificationsRead(on macID: String) -> Bool
}

extension NotificationClearing {
    public func markAllNotificationsRead(on macID: String) async throws -> Int { 0 }
    public func canMarkAllNotificationsRead(on macID: String) -> Bool { canClearNotifications(on: macID) }
}

extension AppStore {
    /// Changes one workspace in place and returns its previous value (for a rollback).
    @discardableResult
    public func updateWorkspace(_ workspaceID: String, _ change: (inout Workspace) -> Void) -> Workspace? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return nil }
        let old = workspaces[index]
        change(&workspaces[index])
        return old
    }
}

extension WorkspaceCreator {
    var arranger: (any WorkspaceArrangementBackend)? { backend as? any WorkspaceArrangementBackend }

    /// Whether the workspace's pin, color, order and read mark can change from here now.
    public func canArrange(_ workspace: Workspace) -> Bool {
        guard canManage(workspace), let arranger else { return false }
        return arranger.canArrange(on: workspace.macID)
    }

    /// Pin Workspace / Unpin Workspace: at once on the phone, undone if the Mac refuses.
    /// A member of a group pins inside its group on a Mac with the document (it stays in its group,
    /// first, with the pin mark), as the Mac's own Pin does; Unpin of such a member keeps it there.
    public func setPinned(_ workspace: Workspace, _ pinned: Bool) {
        guard canArrange(workspace), workspace.isPinnedAnywhere != pinned, let arranger else { return }
        let inGroup = pinned ? workspace.group != nil && arranger.pinsInGroup(on: workspace.macID) : workspace.isPinnedInGroup
        let pinIndex = (store.workspaces.compactMap(\.pinIndex).max() ?? -1) + 1
        let old = store.updateWorkspace(workspace.id) {
            if inGroup {
                $0.isPinnedInGroup = pinned
            } else {
                $0.isPinned = pinned
                $0.pinIndex = pinned ? pinIndex : nil
            }
            // Pin unarchives first (archiving-DESIGN.md rule 5).
            if pinned { $0.isArchived = false }
        }
        arrange(workspace, old: old, failure: pinned ? "Couldn't pin \(workspace.title)" : "Couldn't unpin \(workspace.title)") {
            try await arranger.setPinned(workspace, pinned)
        }
    }

    /// Whether Archive / Unarchive Workspace shows for the workspace (its Mac keeps the document).
    public func canArchive(_ workspace: Workspace) -> Bool {
        guard canArrange(workspace), !workspace.isHome, let arranger else { return false }
        return arranger.canArchive(workspace)
    }

    /// Archive Workspace / Unarchive Workspace: dimmed (or not) at once on the phone, undone if the
    /// Mac refuses; the Mac's document then moves it to the end of its group, or back.
    public func setArchived(_ workspace: Workspace, _ archived: Bool) {
        guard canArchive(workspace), workspace.isArchived != archived, let arranger else { return }
        let old = store.updateWorkspace(workspace.id) {
            $0.isArchived = archived
            // Archive unpins a member pinned in its group (archiving-DESIGN.md rule 5).
            if archived { $0.isPinnedInGroup = false }
        }
        arrange(workspace, old: old, failure: archived ? "Couldn't archive \(workspace.title)" : "Couldn't unarchive \(workspace.title)") {
            try await arranger.setArchived(workspace, archived)
        }
    }

    /// Set Workspace Color… / Reset Workspace Color.
    public func setColor(_ workspace: Workspace, _ color: WorkspaceColor?) {
        guard canArrange(workspace), let arranger else { return }
        let old = store.updateWorkspace(workspace.id) { $0.colorHex = color?.rawValue }
        arrange(workspace, old: old, failure: "Couldn't change the color of \(workspace.title)") {
            try await arranger.setColor(workspace, color)
        }
    }

    /// Mark Workspace as Read / as Unread.
    public func setUnread(_ workspace: Workspace, _ unread: Bool) {
        guard canArrange(workspace), let arranger else { return }
        let old = store.updateWorkspace(workspace.id) { $0.hasUnread = unread }
        // The row reads this device's open too (`Workspace.showsUnread`): Mark as Unread forgets
        // it, or a workspace opened here since its last activity still showed read.
        if unread { store.clearSeen(workspace.id) } else { store.markSeen(workspace.id) }
        arrange(workspace, old: old, failure: unread ? "Couldn't mark \(workspace.title) as unread" : "Couldn't mark \(workspace.title) as read") {
            try await arranger.setUnread(workspace, unread)
        }
    }

    /// Set Icon… / Remove Icon.
    public func setIcon(_ workspace: Workspace, _ icon: String?) {
        guard canArrange(workspace), let arranger else { return }
        let old = store.updateWorkspace(workspace.id) { $0.icon = icon }
        arrange(workspace, old: old, failure: "Couldn't change the icon of \(workspace.title)") {
            try await arranger.setIcon(workspace, icon)
        }
    }

    /// Clear Workspace Name: the Mac's own name comes back with its next list.
    public func clearName(_ workspace: Workspace) {
        guard canArrange(workspace), workspace.hasCustomTitle, let arranger else { return }
        let old = store.updateWorkspace(workspace.id) { $0.hasCustomTitle = false }
        arrange(workspace, old: old, failure: "Couldn't clear the name of \(workspace.title)") {
            try await arranger.clearName(workspace)
        }
    }

    /// Move Workspace Up (-1) / Down (+1) among `visible` (the list's own
    /// section in the Mac's order). The phone swaps the places at once; the
    /// Mac's answer settles them.
    public func move(_ workspace: Workspace, by offset: Int, among visible: [Workspace]) {
        guard canArrange(workspace), let arranger,
              let position = visible.firstIndex(where: { $0.id == workspace.id }),
              visible.indices.contains(position + offset) else { return }
        let neighbour = visible[position + offset]
        // A pinned tile goes to the far side of its neighbour in the Mac's Pinned section.
        if workspace.isPinned { return move(workspace, offset < 0 ? .above : .below, neighbour) }
        // The section's places, every row's: a row with no Mac place takes its position in the list.
        // Swapping only the two rows' places left the others without one, and the list sorts every
        // placed row ahead of the unplaced ones, so Move Up on the third row put it and its neighbour
        // above the first; a later move could give two rows one place and show no move at all.
        var places = visible.enumerated().map { $1.sidebarIndex ?? $0 }
        places.swapAt(position, position + offset)
        let old = zip(visible, places).compactMap { row, place in
            row.sidebarIndex == place ? nil : store.updateWorkspace(row.id) { $0.sidebarIndex = place }
        }
        track(workspace.id) { [weak self] in
            do {
                try await arranger.move(workspace, by: offset, among: visible)
            } catch {
                for row in old { self?.store.updateWorkspace(row.id) { $0.sidebarIndex = row.sidebarIndex } }
                self?.onManageFailure?(workspace, "Couldn't move \(workspace.title)", Self.message(error))
            }
        }
    }

    /// Close Other Workspaces / Close Workspaces Above / Below: each as Close Workspace.
    public func close(_ workspaces: [Workspace]) {
        for workspace in workspaces { close(workspace) }
    }

    /// One Mac's rows of `workspace`'s container in the Mac's sidebar order: what Move Workspace
    /// to Top / to Bottom and Above… / Below… move among. A pinned workspace's container is its
    /// Mac's pinned tiles (T45, Aziz: "Everything should be allowed by default."); an unpinned
    /// one's is its group, else the loose rows.
    public func container(of workspace: Workspace) -> [Workspace] {
        if workspace.isPinned { return pinnedRows(on: workspace.macID) }
        return containers(on: workspace.macID).first { $0.first?.group?.id == workspace.group?.id }
            .flatMap { $0.contains { $0.id == workspace.id } ? $0 : nil } ?? []
    }

    /// One Mac's pinned rows this phone may arrange, in the Mac's Pinned order.
    func pinnedRows(on macID: String) -> [Workspace] {
        store.workspaces.enumerated()
            .filter { $0.element.macID == macID && $0.element.isPinned && canArrange($0.element) }
            .sorted { ($0.element.pinIndex ?? Int.max, $0.offset) < ($1.element.pinIndex ?? Int.max, $1.offset) }
            .map(\.element)
    }

    /// Every container of one Mac's sidebar this phone may arrange (the loose rows, then each
    /// group's members), each in the Mac's order; pinned rows, Home and rows still being made
    /// are left out.
    public func containers(on macID: String) -> [[Workspace]] {
        let rows = store.workspaces
            .filter { $0.macID == macID && !$0.isPinned && !$0.isHome && canArrange($0) }
            .enumerated()
            .sorted { ($0.element.sidebarIndex ?? Int.max, $0.offset) < ($1.element.sidebarIndex ?? Int.max, $1.offset) }
            .map(\.element)
        var order: [String?] = []
        var byGroup: [String?: [Workspace]] = [:]
        for row in rows {
            let key = row.group?.id
            if byGroup[key] == nil { order.append(key) }
            byGroup[key, default: []].append(row)
        }
        // The loose rows first, then the groups in the order their first rows show.
        return ([nil] + order.filter { $0 != nil }).compactMap { byGroup[$0] }
    }

    /// Move Workspace to Top / to Bottom of its container. The list shows the new place at
    /// once; the Mac's answer settles it.
    public func move(_ workspace: Workspace, to edge: WorkspaceEdge) {
        let order = container(of: workspace)
        guard canArrange(workspace), let arranger, let target = edge.anchor(of: workspace, in: order) else { return }
        let (anchor, after) = (target.anchor, target.after)
        let old = reorderLocally(order, to: edge == .top ? [workspace] + order.filter { $0.id != workspace.id }
            : order.filter { $0.id != workspace.id } + [workspace])
        track(workspace.id) { [weak self] in
            do {
                try await arranger.place(workspace, next: anchor, after: after)
            } catch {
                self?.restore(old)
                self?.onManageFailure?(workspace, "Couldn't move \(workspace.title)", Self.message(error))
            }
        }
    }

    /// Move Workspace Above… / Below…: right before or after `target`, a row of the same
    /// container. The list shows the new place at once; the Mac's answer settles it.
    public func move(_ workspace: Workspace, _ side: WorkspaceNeighborMove, _ target: Workspace) {
        let order = container(of: workspace)
        guard canArrange(workspace), let arranger, side.targets(for: workspace, in: order).contains(where: { $0.id == target.id })
        else { return }
        let old = reorderLocally(order, to: side.reordered(workspace, next: target, in: order))
        track(workspace.id) { [weak self] in
            do {
                try await arranger.place(workspace, next: target, after: side == .below)
            } catch {
                self?.restore(old)
                self?.onManageFailure?(workspace, "Couldn't move \(workspace.title)", Self.message(error))
            }
        }
    }

    /// Sort Workspaces by Name / Last Used / Directory on one Mac: every container sorted in
    /// place, shown at once; the Mac's rows move one at a time, as the Mac's own sort moves them.
    public func sortWorkspaces(on macID: String, by key: WorkspaceSortKey) {
        guard let arranger else { return }
        let plans = containers(on: macID).map { order in (order, key.sorted(order)) }.filter { $0.0.map(\.id) != $0.1.map(\.id) }
        guard !plans.isEmpty, let first = plans.first?.0.first else { return }
        let old = plans.flatMap { reorderLocally($0.0, to: $0.1) }
        track("sort-\(macID)") { [weak self] in
            var moved = false
            do {
                for (order, sorted) in plans {
                    for step in WorkspaceSortKey.steps(from: order, to: sorted) {
                        try await arranger.place(step.workspace, next: step.anchor, after: step.after)
                        moved = true
                    }
                }
            } catch {
                // Nothing moved: the old places come back. Some moved: the Mac's list (already
                // read after each move) is the truth, so nothing is put back over it.
                if !moved { self?.restore(old) }
                self?.onManageFailure?(first, "Couldn't sort the workspaces", Self.message(error))
            }
        }
    }

    /// Remove All Workspace Colors on one Mac, as the Mac's own: every workspace there loses its
    /// color at once (each through its own Reset Workspace Color) and every group takes no color
    /// (T45, Aziz: "Everything should be allowed by default.": a phone clears group colors too).
    public func removeAllColors(on macID: String) {
        for workspace in store.workspaces where workspace.macID == macID && workspace.colorHex != nil && canArrange(workspace) {
            setColor(workspace, nil)
        }
        for group in coloredGroups(on: macID) { clearGroupColor(group, on: macID) }
    }

    /// Whether Remove All Workspace Colors has a workspace or group to change on `macID`.
    public func hasColors(on macID: String) -> Bool {
        store.workspaces.contains { $0.macID == macID && $0.colorHex != nil && canArrange($0) } || !coloredGroups(on: macID).isEmpty
    }

    /// Gives `order`'s rows the places of `sorted` (the same rows), their Pinned places for pinned
    /// rows, and returns their old values.
    private func reorderLocally(_ order: [Workspace], to sorted: [Workspace]) -> [Workspace] {
        let pinned = order.first?.isPinned == true
        let places = order.enumerated().map { (pinned ? $1.pinIndex : $1.sidebarIndex) ?? $0 }
        return zip(sorted, places).compactMap { workspace, place in
            store.updateWorkspace(workspace.id) { if pinned { $0.pinIndex = place } else { $0.sidebarIndex = place } }
        }
    }

    private func restore(_ old: [Workspace]) {
        for workspace in old {
            store.updateWorkspace(workspace.id) { ($0.sidebarIndex, $0.pinIndex) = (workspace.sidebarIndex, workspace.pinIndex) }
        }
    }

    private func arrange(_ workspace: Workspace, old: Workspace?, failure: String, _ work: @escaping @MainActor () async throws -> Void) {
        track(workspace.id) { [weak self] in
            do {
                try await work()
            } catch {
                if let old { self?.store.updateWorkspace(old.id) { $0 = old } }
                self?.onManageFailure?(workspace, failure, Self.message(error))
            }
        }
    }
}

/// Close Other Workspaces / Above / Below, as the Mac's palette names them,
/// over the Mac's sidebar order of one Mac's workspaces.
public enum WorkspaceBulkClose: String, CaseIterable, Hashable, Sendable {
    case others, above, below
    /// Close Other Workspaces in Group: the row's group's other workspaces.
    case othersInGroup
    /// Close All Workspaces: every workspace of the Mac (never Home).
    case all

    /// The Mac's titles.
    public var title: String {
        switch self {
        case .others: "Close Other Workspaces"
        case .above: "Close Workspaces Above"
        case .below: "Close Workspaces Below"
        case .othersInGroup: "Close Other Workspaces in Group"
        case .all: "Close All Workspaces"
        }
    }

    /// The workspaces this closes when chosen on `workspace`, in `order`. Home never closes
    /// (the Mac's `HomeRules`).
    public func targets(of workspace: Workspace, in order: [Workspace]) -> [Workspace] {
        guard let index = order.firstIndex(where: { $0.id == workspace.id }) else { return [] }
        let targets: [Workspace] = switch self {
        case .others: order.filter { $0.id != workspace.id }
        case .above: Array(order[..<index])
        case .below: Array(order[(index + 1)...])
        case .othersInGroup:
            workspace.group.map { group in order.filter { $0.id != workspace.id && $0.group?.id == group.id } } ?? []
        case .all: order
        }
        return targets.filter { !$0.isHome }
    }

    /// "Close 3 workspaces?" (the phone asks first; the Mac closes at once).
    public static func question(_ count: Int) -> String {
        count == 1 ? "Close 1 workspace?" : "Close \(count) workspaces?"
    }
}

#if DEBUG
/// Mock mode: every arrangement change is accepted after the mock latency.
extension MockWorkspaceCreationBackend: WorkspaceArrangementBackend, NotificationClearing {
    public func canArrange(on macID: String) -> Bool { true }
    public func setPinned(_ workspace: Workspace, _ pinned: Bool) async throws { try await rename(workspace, to: workspace.title) }
    public func setColor(_ workspace: Workspace, _ color: WorkspaceColor?) async throws { try await rename(workspace, to: workspace.title) }
    public func move(_ workspace: Workspace, by offset: Int, among visible: [Workspace]) async throws { try await rename(workspace, to: workspace.title) }
    public func setUnread(_ workspace: Workspace, _ unread: Bool) async throws { try await rename(workspace, to: workspace.title) }
    public func setIcon(_ workspace: Workspace, _ icon: String?) async throws { try await rename(workspace, to: workspace.title) }
    public func clearName(_ workspace: Workspace) async throws { try await rename(workspace, to: workspace.title) }
    public func place(_ workspace: Workspace, next anchor: Workspace, after: Bool) async throws { try await rename(workspace, to: workspace.title) }
    public func pinsInGroup(on macID: String) -> Bool { true }
    public func canArchive(_ workspace: Workspace) -> Bool { true }
    public func setArchived(_ workspace: Workspace, _ archived: Bool) async throws { try await rename(workspace, to: workspace.title) }
    public func canClearNotifications(on macID: String) -> Bool { true }
    public func clearAllNotifications(on macID: String) async throws {}
}
#endif

/// A folder the person types for New Workspace › Open Folder…: a full path
/// on the Mac (`/…`, `~` or `~/…`). The new workspace's terminal changes to it
/// with a typed `cd`, so a folder whose name a shell's line editor would act
/// on (control or format characters, DEL, a backslash, `!`) is never typed
/// (cmux-next-ios/SECURITY.md "Parity with the Mac app's tab and workspace actions").
public struct WorkspaceFolderPath: Hashable, Sendable {
    public let path: String

    /// Nil for an empty field.
    public init?(_ text: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        path = trimmed
    }

    /// Why this folder can't be opened from the phone, or nil.
    public func refusal(macName: String) -> String? {
        guard path == "~" || path.hasPrefix("~/") || path.hasPrefix("/") else {
            return "Type the folder's full path on \(macName), starting with / or ~/."
        }
        guard Self.isTypable(path) else {
            return "This folder's name has a character a phone never types into a terminal (a backslash, !, or a control character). Open it in cmux on \(macName)."
        }
        return nil
    }

    /// No character a shell's line editor acts on inside quotes.
    public static func isTypable(_ path: String) -> Bool {
        !path.unicodeScalars.contains { scalar in
            let category = scalar.properties.generalCategory
            return category == .control || category == .format || category == .lineSeparator || category == .paragraphSeparator
                || scalar == "\\" || scalar == "!" || scalar.value == 0x7f
        }
    }
}
