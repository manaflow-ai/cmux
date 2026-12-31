import CmuxNextDesign
import Foundation

/// The list's sections as the sidebar document places items (sidebar-v2):
/// one list draws every section's rows with the same row views, the same
/// layout and the same drag. The App maps each machine's workspaces and
/// groups (a group of Pinned or a custom section rides with its machine,
/// `SidebarDocSections`); this puts them where the document has them:
/// - a machine section lists its links, tabs and apps between its rows,
///   in document order (`SidebarNode.item`);
/// - every other section (Pinned, custom, app sections) is a list section
///   (`SectionID.custom`) at its own place in the document order: its items
///   draw in its own arrangement (`SidebarRowKey.block`), and its groups
///   leave their machine and list there as header and member rows. A kept
///   group no other window lists an open workspace of lists there too; one
///   whose open workspace another window lists belongs to it (#25776).
extension SidebarDocProjection {
    /// `sections` arranged as this document places items; `drag` names each row's item and each list section's document section.
    /// `mixesMachines`: the machines draw as one list, so a loose workspace lists in the machine list that holds it
    /// (``guests``); grouped by computer, each stays under its own computer.
    @MainActor public func arrange(_ sections: [SidebarSection], drag: SidebarDocDrag, mixesMachines: Bool = true) -> [SidebarSection] {
        let projection = self
        let sections = mixesMachines ? Self.seatingGuests(sections, projection, drag: drag) : sections
        let bandIDs = Set(projection.bandGroups.map(\.id))
        var pulled: [String: SidebarGroup] = [:]
        var arranged = sections.map { section in
            var section = section.unwrappedHostGroup()
            section.nodes.removeAll { node in
                guard case .group(let group) = node, bandIDs.contains(group.id.rawValue) else { return false }
                // A group whose members sit on more than one machine comes once per machine: one group again.
                if var seen = pulled[group.id.rawValue] {
                    seen.workspaces += group.workspaces
                    pulled[group.id.rawValue] = seen
                } else {
                    pulled[group.id.rawValue] = group
                }
                return true
            }
            if section.machine != nil {
                section.nodes = Self.machineNodes(section, projection, drag: drag)
                // A machine section the person made a remote group keeps its header in one list.
                section.isHostGroup = drag.section(section.id).flatMap { projection.hostGroups.contains($0) } ?? false
                // It draws as one group (user 2026-10-31, Chief msg 19277).
                if section.isHostGroup { section = section.wrappedAsHostGroup() }
            }
            return section
        }
        // A list arranged before (a fold passes the shown list back in) holds the document's sections
        // already: their groups are pulled above, and they come again below, once.
        let made = Set(projection.layout.sections.filter { $0.content != .workspaces }.map(\.id.rawValue))
        arranged.removeAll { if case .custom(let id) = $0.id { made.contains(id) } else { false } }
        // The groups this window lists a workspace of (pulled) stay, and so do the groups under them.
        let elsewhere = projection.bandGroupsNotListedHere(drag: drag, listedHere: Set(pulled.keys))
        // Every section of the document in its order: the sections before the machine lists (Pinned,
        // custom, app sections) draw their items in their own arrangement (a block) and their groups as
        // list rows; the machine lists follow; a section after them lists its groups only.
        var before: [SidebarSection] = [], after: [SidebarSection] = []
        var passedMachines = false
        for layoutSection in projection.layout.sections {
            if layoutSection.content == .workspaces {
                passedMachines = true
                continue
            }
            let id = layoutSection.id.rawValue
            let nodes = projection.bandGroups.filter { $0.section == id }.compactMap { group -> SidebarNode? in
                if let shown = pulled[group.id] { return .group(shown) }
                // Not listed here: another window lists an open workspace of it, or it is another space's; else none
                // does (its header alone, also while its last one closes or a new one waits for its window's row).
                return elsewhere.contains(group.id) ? nil : .group(Self.emptyGroup(group, folds: drag.document?.groupFolds))
            }
            // After the lists a section draws its groups; an app section draws its view (a block) with none.
            guard !passedMachines || !nodes.isEmpty || layoutSection.content == .app else { continue }
            let section = SidebarSection(kind: .custom(SidebarCustomSection(id: id, title: layoutSection.title,
                                                                             showsTitle: false, region: layoutSection.region)), nodes: nodes)
            if passedMachines { after.append(section) } else { before.append(section) }
        }
        let at = arranged.firstIndex { $0.machine != nil } ?? arranged.count
        arranged.insert(contentsOf: before, at: at)
        arranged += after
        let marked = Self.markingDocMarks(Self.withMemberItems(arranged, projection, drag: drag), projection, drag: drag)
        return Self.sortingGroups(marked, projection, drag: drag)
    }

    /// `sections` with each sorted group's workspaces in its sort (`SidebarGroupSort`); its links, tabs and
    /// apps follow the workspace they follow. The document keeps its order: Manual lists it again.
    @MainActor private static func sortingGroups(_ sections: [SidebarSection], _ projection: SidebarDocProjection,
                                                 drag: SidebarDocDrag) -> [SidebarSection] {
        let pinned = projection.pinnedInGroup
        // Every group, manual too: a list arranged before (a fold) may carry an old sort. One `sorts` call per pass.
        var groupIDs: [String] = []
        for section in sections { for case .group(let group) in section.nodes { groupIDs.append(group.id.rawValue) } }
        let request = RustSidebarDocListing.SortsRequest(groups: groupIDs, group_sorts: projection.groupSorts.mapValues(\.rawValue))
        let reply = RustSidebarClient.call(RustSidebarDocListing.op, request, as: RustSidebarDocListing.SortsReply.self)?.sorts
        // When the op does not answer, every group manual (the stored order).
        var sorts = (reply?.count == groupIDs.count ? reply ?? [] : []).map { SidebarGroupSort(rawValue: $0) ?? .manual }.makeIterator()
        return sections.map { section in
            var section = section
            section.nodes = section.nodes.map { node in
                guard case .group(var group) = node else { return node }
                group.sort = sorts.next() ?? .manual
                guard group.sort != .manual else { return .group(group) }
                group.workspaces = group.sort.ordered(group.workspaces) { workspace in
                    drag.item(.workspace(workspace.id)).map { pinned.contains($0) } ?? false
                }
                return .group(group)
            }
            return section
        }
    }

    /// `sections` with each archived row marked (`isArchived`): it draws dimmed (archiving-DESIGN.md); and each member
    /// pinned in its group marked (`isPinnedInGroup`): it draws its pin mark (#56146).
    @MainActor private static func markingDocMarks(_ sections: [SidebarSection], _ projection: SidebarDocProjection,
                                                   drag: SidebarDocDrag) -> [SidebarSection] {
        // Every row, also with none archived: a list arranged before (a fold) may carry an old mark. The marks of every
        // row in list order: loose workspaces, list items, groups, their workspaces and items; at most one `marks`
        // call per pass, about the rows not answered for yet (`RustSidebarDocMarks`).
        typealias Op = RustSidebarDocListing
        var rows: [Op.MarksRequest.Row] = []
        for section in sections {
            for node in section.nodes {
                switch node {
                case .workspace(let workspace): rows.append(.init(item: drag.item(.workspace(workspace.id)), in_group: false))
                case .item(let item): rows.append(.init(item: item.id, in_group: false))
                case .group(let group):
                    rows.append(.init(item: group.id.rawValue, in_group: false))
                    rows += group.workspaces.map { .init(item: drag.item(.workspace($0.id)), in_group: true) }
                    rows += group.items.map { .init(item: $0.item.id, in_group: false) }
                }
            }
        }
        // When the op does not answer for a row, it draws neither archived nor pinned in its group.
        var marks = RustSidebarDocMarks.marks(of: rows, archived: projection.archived, pinned: projection.pinnedInGroup,
                                              kept: drag.document?.mirror.marks).makeIterator()
        func next() -> Op.MarksReply.Mark { marks.next() ?? .init(archived: false, pinned_in_group: false) }
        // A row whose marks stand is passed on as it is (nil here): a written workspace row gets storage of its own,
        // and the set that follows then knows no row as a copy of the one it shows (`SidebarWorkspace.isSameCopy`)
        // and compares every row field by field.
        let writesAll = !RustSidebarDocMarks.isOn
        func mark(_ workspace: SidebarWorkspace) -> SidebarWorkspace? {
            let mark = next()
            guard writesAll || workspace.isArchived != mark.archived || workspace.isPinnedInGroup != mark.pinned_in_group else { return nil }
            var workspace = workspace
            workspace.isArchived = mark.archived
            // Only a member: a stale mark on a loose row is not a pin (`SidebarDocRecords.isPinned(item:)`).
            workspace.isPinnedInGroup = mark.pinned_in_group
            return workspace
        }
        func mark(_ item: SidebarListItem) -> SidebarListItem? {
            let archived = next().archived
            guard writesAll || item.isArchived != archived else { return nil }
            var item = item
            item.isArchived = archived
            return item
        }
        // Written in place: a section no mark changes in keeps its nodes' storage, and so does a group.
        var marked = sections
        for (s, section) in sections.enumerated() {
            for (n, node) in section.nodes.enumerated() {
                switch node {
                case .workspace(let workspace):
                    if let workspace = mark(workspace) { marked[s].nodes[n] = .workspace(workspace) }
                case .item(let item):
                    if let item = mark(item) { marked[s].nodes[n] = .item(item) }
                case .group(var group):
                    let archived = next().archived
                    var changed = writesAll || group.isArchived != archived
                    group.isArchived = archived
                    for (w, workspace) in group.workspaces.enumerated() {
                        guard let workspace = mark(workspace) else { continue }
                        group.workspaces[w] = workspace
                        changed = true
                    }
                    for (i, member) in group.items.enumerated() {
                        guard let item = mark(member.item) else { continue }
                        group.items[i] = SidebarGroupItem(item: item, after: member.after)
                        changed = true
                    }
                    if changed { marked[s].nodes[n] = .group(group) }
                }
            }
        }
        return marked
    }

    /// `sections` with each group's url, tab and app members (`SidebarGroup.items`): a member follows the
    /// workspace member it follows in the document, else the nearest one before it that lists here. A band group's
    /// member that stores its group's space draws only in that space (`Listed.lists(inRoom:groupRoom:)`), as the same
    /// link at Pinned's top level does (`scopedToWindow`).
    @MainActor private static func withMemberItems(_ sections: [SidebarSection], _ projection: SidebarDocProjection,
                                                   drag: SidebarDocDrag) -> [SidebarSection] {
        var byGroup: [String: Group] = [:]
        let bands = Dictionary(projection.bandGroups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var group in projection.bandGroups where !group.listed.isEmpty {
            // A nested group's space is its top-level group's (`Group.followsParent`); the count stops a parent cycle.
            var top = group
            for _ in 0..<bands.count { guard let parent = top.parent.flatMap({ bands[$0] }) else { break }; top = parent }
            group.listed.removeAll { !$0.lists(inRoom: drag.room, groupRoom: top.room, spaces: drag.spaces) }
            byGroup[group.id] = group
        }
        for nodes in projection.machines.values {
            for case .group(let group) in nodes where !group.listed.isEmpty { byGroup[group.id] = group }
        }
        guard !byGroup.isEmpty else { return sections }
        return sections.map { section in
            var section = section
            section.nodes = section.nodes.map { node in
                guard case .group(var group) = node, let placed = byGroup[group.id.rawValue] else { return node }
                var shown: [String: WorkspaceID] = [:]
                for workspace in group.workspaces { if let item = drag.item(.workspace(workspace.id)) { shown[item] = workspace.id } }
                group.items = placed.listed.compactMap { listed in
                    // A link, tab or app nested in a Pinned group keeps the group's room filter. The reducer's
                    // projection carries its record room, but dropping that field here leaked it into every space.
                    if placed.pinned, let room = listed.item.room, let windowRoom = drag.room,
                       SidebarDocItem.owningRoom(room, spaces: drag.spaces) != windowRoom { return nil }
                    var anchor: WorkspaceID?
                    if let after = listed.after, let index = placed.memberItems.firstIndex(of: after) {
                        anchor = placed.memberItems[...index].reversed().lazy.compactMap { shown[$0] }.first
                    }
                    return SidebarGroupItem(item: titled(listed.item), after: anchor)
                }
                return .group(group)
            }
            return section
        }
    }

    /// A built-in's or app's row takes its own title when the document stores none.
    @MainActor private static func titled(_ listed: SidebarListItem) -> SidebarListItem {
        var listed = listed
        if listed.title == listed.ref.value, listed.ref.kind != LayoutItemRef.urlKind {
            listed.title = SidebarItemInfo.fallback(for: listed.ref).title
        }
        return listed
    }

    /// A machine section's nodes in document order with its link rows; a node
    /// the document does not place yet (adopt in flight) keeps its mapped slot.
    @MainActor private static func machineNodes(_ section: SidebarSection, _ projection: SidebarDocProjection, drag: SidebarDocDrag) -> [SidebarNode] {
        guard let docSection = drag.section(section.id),
              let session = projection.machineSections.first(where: { $0.value == docSection })?.key,
              let order = projection.machines[session],
              order.contains(where: { node in
                  switch node {
                  case .link: true
                  case .workspace(let ref, _): ref.sessionID != session
                  case .group: false
                  }
              }) else { return section.nodes }
        var byItem: [String: SidebarNode] = [:]
        for node in section.nodes {
            let item: String? = switch node {
            case .workspace(let workspace) where workspace.machineID != section.machine?.id: projection.placedItem(workspace, drag: drag)
            case .workspace(let workspace): drag.item(.workspace(workspace.id))
            case .group(let group): group.id.rawValue
            case .item(let listed): listed.id
            }
            if let item, byItem[item] == nil { byItem[item] = node }
        }
        // A mapped row the document does not place yet (a new workspace whose item is on the way) keeps
        // its mapped slot: right before the placed row that follows it there, so its item's arrival
        // moves nothing (plans/cmux-next/sidebar-ordering-DESIGN.md).
        var placedIDs = Set<SidebarNode.ID>()
        for entry in order {
            switch entry {
            case .workspace(_, let item): if let node = byItem[item] { placedIDs.insert(node.id) }
            case .group(let group): if let node = byItem[group.id] { placedIDs.insert(node.id) }
            case .link(let listed): if let node = byItem[listed.id] { placedIDs.insert(node.id) }
            }
        }
        var before: [SidebarNode.ID: [SidebarNode]] = [:]
        var waiting: [SidebarNode] = []
        for node in section.nodes {
            guard placedIDs.contains(node.id) else { waiting.append(node); continue }
            if !waiting.isEmpty { before[node.id] = waiting }
            waiting = []
        }
        var nodes: [SidebarNode] = []
        func append(_ node: SidebarNode) {
            nodes += before.removeValue(forKey: node.id) ?? []
            nodes.append(node)
        }
        for entry in order {
            switch entry {
            case .workspace(_, let item):
                if let node = byItem.removeValue(forKey: item) { append(node) }
            case .group(let group):
                if let node = byItem.removeValue(forKey: group.id) { append(node) }
            case .link(let listed):
                // A link row arranged before is this one again.
                byItem.removeValue(forKey: listed.id)
                append(.item(titled(listed)))
            }
        }
        // Unplaced rows after the last placed one keep their mapped order at the end.
        return nodes + waiting
    }

    /// The band groups holding an open workspace another window lists (`SidebarDocDrag.listedElsewhere`), themselves
    /// or in a group under them: they leave this window. It changes with window ownership alone, so the App redraws
    /// when it does (`SidebarRows.show`'s `elsewhere`).
    @MainActor public func bandGroupsListedElsewhere(drag: SidebarDocDrag) -> Set<String> {
        let (groups, elsewhere) = RustSidebarDocListing.bandGroups(self, drag: drag)
        let request = RustSidebarDocListing.ListedElsewhereRequest(groups: groups, elsewhere: elsewhere)
        // When the op does not answer, none leaves (every group lists here, as with no other window).
        return Set(RustSidebarClient.call(RustSidebarDocListing.op, request, as: RustSidebarDocListing.GroupsReply.self)?.groups ?? [])
    }

    /// The band groups whose header this window leaves out when it lists none of their workspaces: the ones another
    /// window lists (`bandGroupsListedElsewhere`) and the ones not of the window's space `drag.room` (spaces.md), with
    /// the groups nested under those. `listedHere`: the groups this window lists a workspace of; they stay, and so do
    /// the groups above them. A nested group follows its parent (`Group.followsParent`).
    @MainActor public func bandGroupsNotListedHere(drag: SidebarDocDrag, listedHere: Set<String> = []) -> Set<String> {
        let (groups, elsewhere) = RustSidebarDocListing.bandGroups(self, drag: drag)
        let request = RustSidebarDocListing.NotListedHereRequest(groups: groups, elsewhere: elsewhere, room: drag.room,
                                                                 spaces: drag.spaces?.sorted(), listed_here: listedHere.sorted())
        // When the op does not answer, none is left out (every group lists here, as with no space filter).
        return Set(RustSidebarClient.call(RustSidebarDocListing.op, request, as: RustSidebarDocListing.GroupsReply.self)?.groups ?? [])
    }

    /// A kept group with no open member (Pinned keeps it): its header alone.
    /// `folds`: the document's confirmed folds (`SidebarDocStore.groupFolds`).
    @MainActor private static func emptyGroup(_ group: Group, folds: [String: Bool]?) -> SidebarGroup {
        // The confirmed fold (a fold's echo rebuilds no projection, `SidebarDocStore.groupFolds`).
        var made = SidebarGroup(id: GroupID(group.id), name: group.name, isCollapsed: folds?[group.id] ?? group.collapsed,
                                icon: group.icon.flatMap { WorkspaceIcon.parse($0) }, workspaces: [])
        // No stored color: no color (no tint, dot, band or line), never a pick.
        made.tint = group.color.flatMap { GroupTint(wire: $0) } ?? .none
        // A group in Pinned reads as pinned, as one with members does (`SidebarDocMachines.model`): else its
        // header offers Pin Group again, which the sidebar refuses (#22259).
        made.isPinned = group.pinned
        made.parent = group.parent.map { GroupID($0) }
        made.depth = group.depth
        return made
    }
}

extension SidebarModel {
    /// A document item the list draws as a row (a link in a machine list), as a layout item a click runs.
    public func listedItem(_ id: LayoutItemID) -> LayoutItem? {
        for section in sections {
            for node in section.nodes {
                for item in node.listedItems where item.id == id.rawValue { // a group's member item too
                    return LayoutItem(id: id, ref: item.ref, label: item.title)
                }
            }
        }
        return nil
    }

    /// The built-ins the list draws as rows (in a group or a machine list), as layout items the App
    /// describes with their band look (`itemInfo`).
    public var listedBuiltIns: [LayoutItem] {
        sections.flatMap { $0.nodes.flatMap(\.listedItems) }.filter { $0.ref.builtIn != nil }
            .map { LayoutItem(id: LayoutItemID($0.id), ref: $0.ref, label: $0.title) }
    }
}

extension SidebarDocStore {
    /// The document's item `id` at any depth (in a group or a machine section too), as a layout item.
    public func placedItem(_ id: LayoutItemID) -> LayoutItem? {
        drawnRecords.items[id.rawValue].map { LayoutItem(id: id, ref: SidebarDocProjection.ref($0.body, id: $0.id)) }
    }

    /// Whether the document as the sidebar draws it (the confirmed document and the changes not yet echoed, the
    /// mirror's rows with no group folded) holds an item showing `ref` at any depth (a band, a group, a machine list).
    /// Every window draws from this one document, whatever its own membership leaves out. Observable per ref: a ref
    /// other than a workspace reads its own cell (`SidebarDocPlacements`), which a workspace made, closed or moved
    /// never wakes; a workspace ref still reads `version` and asks the mirror.
    public func placesItem(with ref: LayoutItemRef) -> Bool {
        guard ref.kind == LayoutItemRef.workspaceKind else { return placements.places(ref, ask: drawnRefs) }
        _ = version
        guard let rows = rows(SidebarViewRequest(live: Array(lastLive))) else { return false }
        return rows.contains { row in
            guard let id = row.item else { return false }
            return (records.items[id].map { SidebarDocProjection.ref($0.body, id: id) } ?? Self.pendingRef(id)) == ref
        }
    }

    /// The first document item (by id) showing `ref` at any depth, as a layout item.
    public func placedItem(with ref: LayoutItemRef) -> LayoutItem? {
        drawnRecords.items.values.sorted { $0.id < $1.id }.lazy
            .first { SidebarDocProjection.ref($0.body, id: $0.id) == ref }
            .map { LayoutItem(id: LayoutItemID($0.id), ref: ref) }
    }

    /// Stores the page icon address `known` gives for each url item (an open
    /// tab's favicon, learned by the App's favicon store) on the item, once
    /// per address: `item.update {patch: {icon_url}}`, no undo step.
    public func storeIconURLs(_ known: (String) -> String?) {
        guard isActive else { return }
        var ops: [[String: Any]] = []
        for item in records.items.values {
            guard case .url(let page, _) = item.body, let address = known(page), address != item.iconURL,
                  requestedIconURLs[item.id] != address else { continue }
            requestedIconURLs[item.id] = address
            ops.append(["op": "item.update", "id": item.id, "patch": ["icon_url": address]])
        }
        if !ops.isEmpty { send(ops: ops, title: Self.moveTitle, undoable: false) }
    }
}
