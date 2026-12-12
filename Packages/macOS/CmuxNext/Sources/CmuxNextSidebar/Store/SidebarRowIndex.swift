import AppKit
import CmuxNextSignposts

/// Where each workspace row sits in a window's sections, so a row content
/// change (agent status, OSC 7501 program status, title, unread, progress,
/// favicon) reaches its one row without a structural rebuild
/// (.cmux-scratch/sidebar-rewrite/CONTRACT.md "SidebarRowIndex": workspace
/// ref -> visible row view; a status tick configures one row).
///
/// Built once per structural change (O(n)); each lookup is O(1).
nonisolated struct SidebarRowIndex: Sendable {
    /// A workspace row's place: its section, its node, and its slot in that
    /// node's group (nil for a loose row).
    struct Path: Hashable, Sendable {
        var section: Int
        var node: Int
        var member: Int?
    }

    /// Every place a workspace is listed (a launch can list a saved row beside its live one).
    private var paths: [WorkspaceID: [Path]] = [:]

    init(_ sections: [SidebarSection]) {
        for (s, section) in sections.enumerated() {
            for (n, node) in section.nodes.enumerated() {
                switch node {
                case let .workspace(ws):
                    paths[ws.id, default: []].append(Path(section: s, node: n, member: nil))
                case let .group(group):
                    for (m, ws) in group.workspaces.enumerated() {
                        paths[ws.id, default: []].append(Path(section: s, node: n, member: m))
                    }
                case .item:
                    continue
                }
            }
        }
    }

    func paths(of id: WorkspaceID) -> [Path] { paths[id] ?? [] }

    static func workspace(at path: Path, in sections: [SidebarSection]) -> SidebarWorkspace {
        switch sections[path.section].nodes[path.node] {
        case let .workspace(ws): ws
        case let .group(group): group.workspaces[path.member ?? 0]
        case let .item(item): SidebarWorkspace(id: WorkspaceID(item.id), title: item.title) // never indexed: no path names an item row
        }
    }

    static func set(_ row: SidebarWorkspace, at path: Path, in sections: inout [SidebarSection]) {
        sections[path.section].setRow(row, node: path.node, member: path.member)
    }

    /// Whether `nodes[node]` is the node `nodeID` (the same loose row or the same group) and lists workspace `id` there
    /// (at `member`, in a group): the same place in another copy of the rows.
    static func lists(_ id: WorkspaceID, in nodeID: SidebarNode.ID, node n: Int, member: Int?, in nodes: [SidebarNode]) -> Bool {
        guard nodes.indices.contains(n), nodes[n].id == nodeID else { return false }
        switch nodes[n] {
        case let .workspace(ws): return member == nil && ws.id == id
        case let .group(group):
            guard let member, group.workspaces.indices.contains(member) else { return false }
            return group.workspaces[member].id == id
        case .item: return false
        }
    }

    /// Where `rows` lists `id`, looked for from `near` outward: a set that adds or closes a few rows moves the others a
    /// few places, so the row is found in about as many steps.
    static func position(of id: WorkspaceID, near: Int, in rows: [SidebarWorkspace]) -> Int? {
        var down = min(near, rows.count - 1), up = down + 1
        while down >= 0 || up < rows.count {
            if down >= 0 { if rows[down].id == id { return down }; down -= 1 }
            if up < rows.count { if rows[up].id == id { return up }; up += 1 }
        }
        return nil
    }

    /// `patch` as the row listed at `listed`'s place: that copy's row state, machine and document marks stay, as a
    /// patch leaves them (`SidebarModel.patchWorkspaces`).
    static func row(_ patch: SidebarWorkspace, at listed: SidebarWorkspace) -> SidebarWorkspace {
        var row = patch
        (row.rowState, row.machineID, row.isArchived, row.isPinnedInGroup) = (listed.rowState, listed.machineID, listed.isArchived, listed.isPinnedInGroup)
        return row
    }

    /// Writes each of `rows` over its listed rows in `sections` in place, through the paths this index holds for
    /// them (each copy keeps its row state and machine, as `patching` does): a row change visits that row's paths
    /// only, the same at 3,000 rows as at 10. `keepingDocumentMarks`: each copy also keeps what the sidebar document
    /// set on its row (archived, pinned in its group), for rows the feed made without the document.
    func patch(_ rows: some Sequence<SidebarWorkspace>, in sections: inout [SidebarSection], keepingDocumentMarks: Bool = false) {
        for row in rows {
            for path in paths(of: row.id) {
                let old = Self.workspace(at: path, in: sections)
                var copy = row
                copy.rowState = old.rowState
                copy.machineID = old.machineID
                if keepingDocumentMarks { (copy.isArchived, copy.isPinnedInGroup) = (old.isArchived, old.isPinnedInGroup) }
                Self.set(copy, at: path, in: &sections)
            }
        }
    }

    /// `sections` with each of `rows` written over the listed row of the
    /// same id (its row state and machine kept). One walk, for a copy of the
    /// rows that has no index (the App's live rows under pending edits).
    static func patching(_ rows: [SidebarWorkspace], in sections: [SidebarSection]) -> [SidebarSection] {
        guard !rows.isEmpty else { return sections }
        let changed = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        func patched(_ ws: SidebarWorkspace) -> SidebarWorkspace {
            guard var row = changed[ws.id] else { return ws }
            row.rowState = ws.rowState
            row.machineID = ws.machineID
            return row
        }
        var result = sections
        for s in result.indices {
            for n in result[s].nodes.indices {
                switch result[s].nodes[n] {
                case let .workspace(ws):
                    if changed[ws.id] != nil { result[s].nodes[n] = .workspace(patched(ws)) }
                case var .group(group):
                    guard group.workspaces.contains(where: { changed[$0.id] != nil }) else { continue }
                    group.workspaces = group.workspaces.map(patched)
                    result[s].nodes[n] = .group(group)
                case .item:
                    continue
                }
            }
        }
        return result
    }
}

extension SidebarListView {
    /// Shows row content changes of listed workspaces (`SidebarModel.patchWorkspaces`):
    /// each row's new content goes into the shown layout and its realized
    /// view (plus its group header, which draws the members' activity and
    /// unread total) is configured again. Only a row whose
    /// height changes reloads the layout; nothing rebuilds the sections.
    func patchRows(_ patched: [SidebarWorkspace]) {
        SidebarPerfCounters.add(.rowPatches, patched.count)
        let signpost = Signposter.stall.begin(.stallSidebarRows, "kind=patch")
        defer { Signposter.stall.end(.stallSidebarRows, signpost) }
        // A height change lays the list out again (outside the timed patch: `reload` times itself), with no
        // motion unless the user asked for it, and not under the pointer (`showModelChange`, calm-sidebar-movement);
        // provisional rows swap in place, as on any reload (`SidebarView.animatesReload`).
        // A changed height leaves the shown layout behind the model until that reload: no insert splices onto it. The
        // reload moves the rows below the changed ones (`spliceHeights`), laying out none (cmuxterm-hq#13493).
        // A Pin or Unpin inside a group that moves no row comes as a patch: it flies as a reload's does (+PinFlight).
        let flies = startPatchedPinFlight(patched)
        if SidebarPerfCounters.timed({ patchRowsNow(patched) }) { spliceBase = nil; showModelChange(animates: !model.sections.contains(where: \.hasProvisionalRows)) }
        if flies { followPinFlight() }
    }

    /// Whether the model's last set only closed or moved one loose row of section `id` and the list has yet to show it
    /// (`spliceRemoval`): the list's copy of that section is the one the splice starts from, so a row patch that comes
    /// before the reload leaves it as drawn. The splice writes the section as the model has it, the patch included.
    func awaitsRemovalSplice(in id: SectionID) -> Bool {
        guard let removal = model.rowRemoval, removal.to == model.sectionsRevision, removal.content == model.contentRevision,
              spliceBase?.revision == removal.from else { return false }
        return removal.section.id == id || removal.insertion?.section.id == id
    }

    /// Patches each row in place; true when one row's height changed.
    func patchRowsNow(_ patched: [SidebarWorkspace]) -> Bool {
        spacePages.cachesTookChange(at: model.structureRevision)
        var options: SidebarLayoutOptions?
        var heightChanged = false
        let shownCard = hoverCard.shownID
        let shownGroupCard = hoverCard.shownGroupID
        // Over rows of an earlier set than the model's the list's sections and groups stay as it drew them: a fold
        // splices them, and the set's reload takes the model's (`drawsEarlierSet`).
        let earlier = drawsEarlierSet
        for ws in patched {
            // The hover cards show no "Now:" step: a working agent's new step (many a second) rebuilds no card.
            let previous = workspaces[ws.id]
            let cardChanged = previous.map { var old = $0; old.agentStep = ws.agentStep; return old != ws } ?? true
            workspaces[ws.id] = ws
            var written: GroupID? // the group whose copy here took the row
            for path in model.rowIndex?.paths(of: ws.id) ?? [] {
                let modelRows = model.sections
                let sectionID = modelRows[path.section].id
                let listed = SidebarRowIndex.workspace(at: path, in: modelRows) // this place's row, its own row state
                // The list's caches take the row in place. A copy of the model's section (and group) shared its
                // storage, so the model's next in-place write (`SidebarRowIndex.set`) copied that section's whole node
                // list: O(rows) per patch with a list attached.
                // (The checks read the caches in one expression each: a copy held over the write would make it copy.)
                let nodeID = modelRows[path.section].nodes[path.node].id
                if sections[sectionID].map({ SidebarRowIndex.lists(ws.id, in: nodeID, node: path.node, member: path.member, in: $0.nodes) }) == true {
                    sections[sectionID]?.setRow(listed, node: path.node, member: path.member)
                } else if !awaitsRemovalSplice(in: sectionID), !earlier, !reloadDelta.isOn {
                    sections[sectionID] = modelRows[path.section] // another arrangement than the shown one: as the model has it
                } // With the delta the list keeps the arrangement it drew: the next reload reads the change from it.
                // A group header draws its members' activity and unread total when
                // collapsed, where the member has no row: configure it whatever shows.
                if let member = path.member, case let .group(modelGroup) = modelRows[path.section].nodes[path.node] {
                    let groupID = modelGroup.id
                    if groups[groupID].map({ $0.workspaces.indices.contains(member) && $0.workspaces[member].id == ws.id }) == true {
                        groups[groupID]?.workspaces[member] = listed
                        written = groupID
                    } else if !earlier {
                        groups[groupID] = modelGroup
                    } else if patchDrawnMember(listed, near: member, in: groupID) {
                        written = groupID // the set moved the row inside its group: the same member, another place
                    }
                    reconfigure(.group(groupID))
                    // The shown card is this group's or an ancestor's: a parent's card counts its subgroups.
                    if cardChanged, let shownGroupCard, groupSubtrees[shownGroupCard]?.contains(groupID) ?? (shownGroupCard == groupID) {
                        hoverCards.contentChanged(WorkspaceHoverCardController.targetID(shownGroupCard))
                    }
                }
            }
            if cardChanged, shownCard == ws.id { hoverCards.contentChanged(WorkspaceHoverCardController.targetID(ws.id)) }
            // An agent-started session that began or stopped waiting on the person shows or hides again
            // (`SidebarSessionTreeState.hidesStarted`): the list lays out, whether it draws the row now or not.
            if SidebarSessionTree.shared.drawn(keeping: model.keptStartedRows)?.patchChangesHidden(from: previous, to: ws) == true {
                heightChanged = true
                continue
            }
            guard let row = displayed.row(for: .workspace(ws.id)), let section = sections[row.section] else {
                // A session a folded parent hides: the parent's roll-up counts its state, so the list lays out
                // again when that state moves, not on each step or title it reports.
                if SidebarSessionTree.shared.drawn?.patchChangesRollUp(from: previous, to: ws, lists: model.listsHolding(ws.id)) == true {
                    heightChanged = true
                    pendingHeights = (nil, [:]) // the parent's row changes: no height splice shows it
                }
                continue
            }
            // The set took the row out of the group the list draws it in: that group's copy and header take the patch.
            if earlier, let drawn = row.group, drawn != written, patchDrawnMember(ws, near: row.siblingIndex, in: drawn) { reconfigure(.group(drawn)) }
            let o = options ?? self.options(includeGap: true)
            options = o
            var content = o.rowContent(ws, machine: SidebarLayout.machineLabel(section, options: o))
            content.treeDepth = row.content?.treeDepth ?? 0 // a patch moves no row: it stays where the tree put it
            (content.treeFold, content.rollUp) = (row.content?.treeFold, row.content?.rollUp) // and keeps its chevron and roll-up
            let m = metrics.resolved(for: o)
            guard m.height(for: content) == row.height else {
                heightChanged = true
                // The first height change since the last reload names the full layout it changes; a later one keeps it.
                if pendingHeights == nil { pendingHeights = (spliceBase, [:]) }
                pendingHeights?.rows[row.key] = content
                continue
            }
            pendingHeights?.rows[row.key] = nil // back to the height it shows: nothing left to move for it
            displayed.setContent(content, for: row.key)
            keepPatch(content, for: row.key) // a held drag's look keeps it (`SidebarListView+HeldDragChange`)
            reconfigure(row.key)
        }
        return heightChanged
    }

    /// Shows band look changes (`SidebarModel.itemInfo`) of the built-ins listed as rows (the Chief in a group
    /// or a machine list): no info change reloads the list, so their realized views are configured again.
    /// Only the changed infos are visited.
    func patchItemInfo(from old: [LayoutItemID: SidebarItemInfo], to new: [LayoutItemID: SidebarItemInfo]) {
        for id in Self.changedItemInfo(from: old, to: new) where listItems[id.rawValue]?.ref.builtIn != nil {
            reconfigure(.item(id.rawValue))
        }
    }

    /// The items whose info `new` adds, changes or drops from `old`.
    static func changedItemInfo(from old: [LayoutItemID: SidebarItemInfo], to new: [LayoutItemID: SidebarItemInfo]) -> [LayoutItemID] {
        new.compactMap { old[$0.key] == $0.value ? nil : $0.key } + old.keys.filter { new[$0] == nil }
    }

    /// Configures `key`'s realized view from the shown layout; a row with no view is drawn when it scrolls in.
    private func reconfigure(_ key: SidebarRowKey) {
        guard let view = rowViews[key], let row = displayed.row(for: key) else { return }
        configure(view, row: row, animated: false)
    }
}

extension SidebarListViewComponents {
    /// Writes `row` over the member of its id in the list's own copy of `group`, which lists it at another place than
    /// the model does (`SidebarRowIndex.position(of:near:in:)`); the copy keeps its own row state and marks. False
    /// when that copy lists no such member.
    func patchDrawnMember(_ row: SidebarWorkspace, near: Int, in group: GroupID) -> Bool {
        // (Each read of the cache ends before the write: a copy held over it would make the write copy every member.)
        guard let at = groups[group].flatMap({ SidebarRowIndex.position(of: row.id, near: near, in: $0.workspaces) }),
              let listed = groups[group]?.workspaces[at] else { return false }
        groups[group]?.workspaces[at] = SidebarRowIndex.row(row, at: listed)
        return true
    }
}

nonisolated extension SidebarLayout {
    /// The indices of the rows that may reach into `minY..<maxY`: from the
    /// last row starting at or above `minY` to the last starting above
    /// `maxY` (rows are sorted by y). O(log n) to find, then only those rows.
    func rowIndices(from minY: CGFloat, to maxY: CGFloat) -> Range<Int> {
        let start = lastIndex(startingAtOrBefore: minY) ?? 0
        let end = lastIndex(startingAtOrBefore: maxY).map { $0 + 1 } ?? 0
        return start..<max(start, end)
    }

    /// Whether `section` keeps its header (and its fold) in the one-list sidebar, where other
    /// computers' sections draw none: a remote group the person made, the local Chief's
    /// workspaces, which read as one collapsible "Chief" group of their own, never as the rows
    /// after the last group above them (Leo 2026-10-21), and a Cloud machine, whose rows otherwise
    /// floated under this Mac's last group with no machine over them (Leo 2026-10-29: "why is there
    /// all this weird stuff at the bottom of the sidebar"). A remote group that draws as one sidebar
    /// group (``SidebarSection/drawsAsGroup``) has its group bar instead. The one rule for every header kind.
    static func keepsHeaderInOneList(_ section: SidebarSection) -> Bool {
        // A Cloud machine has no header of its own (2026-11-10: a Cloud chat's workspace is an ordinary row
        // with no cloud mark, cmux#55668; the machine's name is never shown): only a remote group a person made.
        section.isHostGroup && !section.drawsAsGroup
    }

    /// The computer a workspace row of `section` names in the one-list sidebar
    /// (an expanded row's meta line, the row's accessibility label) (never this Mac, nor the Chief on it, whose workspaces
    /// read like this Mac's: their hover card says who started them), with its
    /// status when it cannot connect; nil otherwise. The one rule for `make` and a row update.
    static func machineLabel(_ section: SidebarSection, options o: SidebarLayoutOptions) -> String? {
        guard o.flattensMachines, let machine = section.machine, machine.kind != .local
        else { return nil }
        // A Cloud row never names its machine (its chat's tab wears the cloud): only a status the person must act on is said.
        if machine.kind == .cloud { return o.machineStatusLabels[machine.id] }
        return o.machineStatusLabels[machine.id].map { machine.name + WorkspaceRowContent.separator + $0 } ?? machine.name
    }
}

nonisolated extension SidebarSection {
    /// Writes `row` at `nodes[node]` (its group's `member`, in a group) in place.
    mutating func setRow(_ row: SidebarWorkspace, node n: Int, member: Int?) {
        // The node is swapped out in place first: a `switch` over `nodes[n]` holds a copy of the node list
        // while its cases write, so every write copied the section's whole node list (O(rows) per row patch).
        var node = SidebarNode.workspace(row)
        swap(&node, &nodes[n])
        switch node {
        case .workspace:
            return
        case var .group(group):
            node = .workspace(row) // the group's members are held by `group` alone: the write below is in place
            group.workspaces[member ?? 0] = row
            nodes[n] = .group(group)
        case .item:
            nodes[n] = node
        }
    }

    /// `sections` with `rows` written over the listed rows of the same ids
    /// (each keeps its row state and machine): a row content update to a
    /// copy of the rows (`SidebarModel.patchWorkspaces` updates the model's).
    public static func patching(_ rows: [SidebarWorkspace], in sections: [SidebarSection]) -> [SidebarSection] {
        SidebarRowIndex.patching(rows, in: sections)
    }

    /// Where each row of a copy of the rows sits (one walk per structural change), so a row content update writes
    /// its rows in place instead of walking and copying every section (`SidebarRows.patch` under 3,000 workspaces).
    public struct RowPlaces: Sendable {
        private var index: SidebarRowIndex?
        /// No places yet: the first patch finds them in the sections it patches.
        public init() {}

        /// `patching`'s result, written into `sections`, which must be the rows of the first patch since this was made
        /// (rows patched since included: a patch moves no row). Make a new one when the sections change otherwise.
        public mutating func patch(_ rows: [SidebarWorkspace], in sections: inout [SidebarSection]) {
            guard !rows.isEmpty else { return }
            let index = index ?? SidebarRowIndex(sections)
            self.index = index
            index.patch(rows, in: &sections)
        }
    }
}
