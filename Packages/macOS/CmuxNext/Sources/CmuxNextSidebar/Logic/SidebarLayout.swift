public import CoreGraphics
import Accelerate
import Foundation

/// Flattened sidebar: rows with frames, plus the live gap when dragging.
public nonisolated struct SidebarLayout: Hashable, Sendable {
    public private(set) var rows: [SidebarRow]
    /// Key to row index, so lookups stay O(1) with 10,000 workspaces, and a fold's splice rehashes no row.
    private var index: SidebarLayoutKeyIndex
    public var totalHeight: CGFloat
    /// Top of the open gap, if any.
    public var gapY: CGFloat?
    /// Height of the visible gap placeholder.
    public var gapHeight: CGFloat
    /// How far the gap pushes following rows down (height plus spacing).
    /// Pass this to `DropResolver.baseY(forDisplayY:gapY:gapHeight:)`.
    public var gapShift: CGFloat
    /// The spacing between consecutive rows. Hit testing gives it to the
    /// rows on either side, so rows tile and the pointer is never between
    /// two of them (Leo 2026-10-13: the hover flickered off in the gaps).
    public var rowSpacing: CGFloat = 0
    /// The session tree's Pinned chats (`SidebarChatHistoryState.pinnedHeight`): where the block
    /// starts, above the workspaces; nil without one. No row: the list draws the block itself.
    public var pinnedChatsY: CGFloat?
    /// The Earlier chats block's top, under the workspaces; nil without one.
    public var earlierChatsY: CGFloat?
    /// The Rust handle that holds these rows too (``SidebarLayoutHandle``), made at the first splice after `make` and
    /// shared by this value's copies; nil before one. How splices are answered: no part of `==` or the hash.
    var handle: SidebarLayoutHandle?
    /// The handle's token for exactly these rows; 0 when it holds other rows (another copy's, or these before a
    /// change it was not told of) and the next splice seeds it again.
    var token: UInt64 = 0

    public init(rows: [SidebarRow], totalHeight: CGFloat, gapY: CGFloat?, gapHeight: CGFloat, gapShift: CGFloat) {
        self.rows = rows
        self.totalHeight = totalHeight
        self.gapY = gapY
        self.gapHeight = gapHeight
        self.gapShift = gapShift
        self.index = SidebarLayoutKeyIndex(rows: rows)
    }

    /// Made per use: a layout carries its handle, so none is shared through a stored value.
    public static var empty: SidebarLayout { SidebarLayout(rows: [], totalHeight: 0, gapY: nil, gapHeight: 0, gapShift: 0) }

    public func row(for key: SidebarRowKey) -> SidebarRow? { index.position(of: key).map { rows[$0] } }

    /// The position of `key`'s row in `rows`, or nil.
    func position(of key: SidebarRowKey) -> Int? { index.position(of: key) }

    /// Replaces `rows[range]` with `new` and moves every row after them by `dy` (a group's fold,
    /// `folding`): the cost is the replaced rows plus one move per later row; no key is hashed again.
    ///
    /// The handle is not told (a drag's look, a group drag's gap): `SidebarLayoutChange` is the one caller that keeps it.
    mutating func replaceRows(_ range: Range<Int>, with new: [SidebarRow], shiftingFollowingBy dy: CGFloat) {
        token = 0
        rows.replaceSubrange(range, with: new)
        if dy != 0 {
            Self.shiftY(of: &rows, from: range.lowerBound + new.count, by: dy)
            totalHeight += dy
        }
        index.splice(start: range.lowerBound, removed: range.count, inserted: new.map(\.key), rows: rows)
    }

    /// Moves the y of `rows[start...]` by `dy`: one strided vector add over the rows' `y` field (no row is
    /// copied), so a fold at 10,000 workspaces moves the rows below it in microseconds; a plain loop without it.
    private static func shiftY(of rows: inout [SidebarRow], from start: Int, by dy: CGFloat) {
        let count = rows.count - start
        guard count > 0 else { return }
        let stride = MemoryLayout<SidebarRow>.stride
        guard CGFloat.NativeType.self == Double.self, let offset = MemoryLayout<SidebarRow>.offset(of: \SidebarRow.y),
              stride % MemoryLayout<Double>.stride == 0, offset % MemoryLayout<Double>.alignment == 0 else {
            for i in start..<rows.count { rows[i].y += dy }
            return
        }
        var add = Double(dy)
        rows.withUnsafeMutableBytes { bytes in
            // crash-allow: `y` is a stored CGFloat (Double) at `offset` in each row, rows are `stride` bytes apart,
            // and the buffer holds `rows.count` rows; the add writes only those `count` doubles.
            guard let base = bytes.baseAddress else { return }
            let first = (base + start * stride + offset).assumingMemoryBound(to: Double.self)
            vDSP_vsaddD(first, vDSP_Stride(stride / MemoryLayout<Double>.stride), &add, first,
                        vDSP_Stride(stride / MemoryLayout<Double>.stride), vDSP_Length(count))
        }
    }

    /// Gives the workspace row at `position` new content of a new height (a row update that changed its height) and moves
    /// every row after it by the difference: one vector add of their y, as a fold; no row is built again and no key is
    /// hashed again, so the cost is the same at 100 rows as at 10,000.
    ///
    /// The handle follows with two numbers (`cmux_sidebar_layout_resize`): a height change seeds nothing again.
    mutating func resizeRow(at position: Int, to height: CGFloat, content: WorkspaceRowContent) {
        if !rows[position].sharesTreePlace(with: content) { token = 0 }
        let dy = height - rows[position].height
        rows[position].height = height
        rows[position].content = content
        guard dy != 0 else { return }
        Self.shiftY(of: &rows, from: position + 1, by: dy)
        totalHeight += dy
        if let handle, token != 0 { token = handle.resize(token: token, position: position, height: height) }
    }

    /// Replaces the row at `position` with `row` of the same key and frame (a header's fold flag).
    mutating func setRow(_ row: SidebarRow, at position: Int) {
        token = 0
        rows[position] = row
    }

    /// Changes `rows[range]` in place, keys and frames kept (a splice's renumbering of the rows after it): no row is copied.
    mutating func updateRows(_ range: Range<Int>, _ change: (inout SidebarRow) -> Void) {
        token = 0
        for i in range { change(&rows[i]) }
    }

    // Equal layouts draw the same: the key index is how lookups are found, not what is drawn.
    public static func == (lhs: SidebarLayout, rhs: SidebarLayout) -> Bool {
        lhs.rows == rhs.rows && lhs.totalHeight == rhs.totalHeight && lhs.gapY == rhs.gapY && lhs.gapHeight == rhs.gapHeight
            && lhs.gapShift == rhs.gapShift && lhs.rowSpacing == rhs.rowSpacing
            && lhs.pinnedChatsY == rhs.pinnedChatsY && lhs.earlierChatsY == rhs.earlierChatsY
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rows)
        hasher.combine(totalHeight)
        hasher.combine(gapY)
        hasher.combine(gapHeight)
        hasher.combine(gapShift)
        hasher.combine(rowSpacing)
        hasher.combine(pinnedChatsY)
        hasher.combine(earlierChatsY)
    }

    /// Replaces a workspace row's content in place, keeping its frame
    /// (a row update whose height is unchanged, `SidebarListView.patchRows`). The handle keeps its token unless the
    /// row's place in the session tree changed (`sharesTreePlace`): that is all a rule reads of a drawn row's content.
    mutating func setContent(_ content: WorkspaceRowContent, for key: SidebarRowKey) {
        guard let i = index.position(of: key) else { return }
        if !rows[i].sharesTreePlace(with: content) { token = 0 }
        rows[i].content = content
    }

    public static func make(
        sections: [SidebarSection],
        metrics base: SidebarLayoutMetrics,
        options o: SidebarLayoutOptions = SidebarLayoutOptions()
    ) -> SidebarLayout {
        // Expanded rows and headers are two lines. One `resolved` for every sizing site.
        let m = base.resolved(for: o)
        // A new workspace's drop gap is a row.
        let gapHeight = max(0, o.gapHeight)
        if o.hidesWorkspaces { return .empty }
        // A row per key: a workspace id two machines list draws once (`listingEachWorkspaceOnce`).
        let once = Self.listingEachWorkspaceOnce(sections)
        // Archived rows leave the lists: Settings > Sidebar > Archived Workspaces lists them (cmux#51635).
        let live = Self.hidesArchived(o) ? Self.withoutArchived(once, keeping: o.activeWorkspaceID) : once
        // Projects and Recents takes the loose rows out of the computers' lists; they draw under "Recents" after them.
        let recents = Self.drawsRecents(o) ? Self.splittingRecents(live, options: o) : nil
        var sections = recents?.sections ?? live
        var rows: [SidebarRow] = []
        var y = m.topPadding
        var gapY: CGFloat?
        let filtering = o.filterMatches != nil
        // One machine needs no machine header: its name adds nothing.
        let machineCount = SidebarSection.machineCount(sections)
        // One list (cx-mdo0, Lawrence 2026-10-10: "just have linear list of
        // workspaces", like a browser): no "Projects" header and no computer
        // header or status row. A computer that cannot connect says so on its
        // workspaces' second line; the computer itself lives in Cloud/machines.
        // An empty computer shows nothing, unless no computer has a row (the
        // first one keeps its empty placeholder, a drop target).
        let listsAnyMachineRow = sections.contains { $0.machine != nil && !$0.nodes.isEmpty }
        var previousWasMachine = false
        // After a document section, what the next section adds: the row spacing under its block, or nothing under its drop
        // zone (or the drop's gap there), a run or a top band's last group, which already end with it. nil: a section gap.
        var afterBlock: CGFloat?
        var shownEmptyMachine = false

        func openGapIfNeeded(section: SectionID, group: GroupID?, index: Int) {
            Self.openGap(section: section, group: group, index: index, options: o, height: gapHeight, metrics: m, y: &y, gapY: &gapY)
        }

        // The session tree's chat history, never while filtering.
        var chats = SidebarChatHistoryPlacement(filtering ? nil : o.chatHistory, metrics: m)
        let needsEmptyPinned = (o.emptyDocSections.contains(SidebarDocStore.pinnedSection)
            || o.gap?.section == .custom(SidebarDocStore.pinnedSection))
            && !sections.contains(where: { $0.id == .custom(SidebarDocStore.pinnedSection) })
        if needsEmptyPinned {
            let insertAt = sections.firstIndex(where: { $0.machine != nil }) ?? sections.count
            sections.insert(
                SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection, title: "", showsTitle: false, region: .top)), nodes: []),
                at: insertAt
            )
        }
        let lastMachine = sections.lastIndex { $0.machine != nil }

        var firstSection = true, statusShown = false, statusListed = false
        var projectsHeaded = false, recentsPlaced = false
        // Projects' "Show N more" and the Recents list, once, right after the last computer's rows.
        func placeRecents() {
            guard let recents, !recentsPlaced else { return }
            recentsPlaced = true
            let before = rows.count
            Self.appendRecents(recents, firstRow: rows.isEmpty, options: o, metrics: m, to: &rows, y: &y)
            if rows.count != before { firstSection = false }
        }
        for (sectionIndex, section) in sections.enumerated() {
            if let lastMachine, sectionIndex > lastMachine {
                placeRecents()
                let before = y
                chats.placeEarlier(&y)
                // History drawn above: the sections after it no longer start the list.
                if y != before { firstSection = false }
            }
            // Group by Status lays every computer's rows out once, in place of their sections (`SidebarLayout+Status`).
            if o.grouping.byStatus && !filtering && section.machine != nil {
                if !statusShown {
                    statusShown = true
                    let (start, pinnedChatsY) = (y, chats.pinnedY)
                    let status = statusRows(sections, spacing: firstSection ? 0 : afterBlock ?? m.sectionSpacing, chats: &chats, options: o, metrics: m, y: &y)
                    // Nothing listed (no visible workspace, no pinned chat): no spacing, and the sections around it
                    // lay out as if the computers were not there.
                    statusListed = !status.isEmpty || chats.pinnedY != pinnedChatsY
                    if statusListed { rows += status } else { y = start }
                }
                if statusListed { (firstSection, previousWasMachine, afterBlock) = (false, false, nil) }
                continue
            }
            // Nodes that remain, with their visible children.
            var nodes: [(node: SidebarNode, children: [SidebarWorkspace])] = []
            // Nested groups (remote-groups-DESIGN.md slice 2) list flat, a group before its
            // subgroups: a group under a collapsed or hidden one hides too, and with a filter a
            // group shows while a group under it has a match (the path to the match).
            var hiddenGroups = Set<GroupID>()
            // Groups that hold a subgroup: never drawn as empty, their subgroups follow them.
            let subgroupParents = Set(section.nodes.compactMap { node -> GroupID? in
                if case let .group(child) = node { child.parent } else { nil }
            })
            let pathToMatch = filtering ? Self.pathToMatch(section, visible: o.visible) : []
            for node in section.nodes {
                switch node {
                case let .workspace(ws):
                    if o.visible(ws) { nodes.append((node, [ws])) }
                case let .group(group):
                    if let parent = group.parent, hiddenGroups.contains(parent) {
                        hiddenGroups.insert(group.id)
                        continue
                    }
                    if group.id == o.excludedGroup {
                        hiddenGroups.insert(group.id)
                        continue
                    }
                    let children = group.workspaces.filter(o.visible)
                    // A group emptied by the drag keeps its header (it is a
                    // valid target); a group emptied by the filter hides.
                    if filtering && children.isEmpty && !pathToMatch.contains(group.id) {
                        hiddenGroups.insert(group.id)
                        continue
                    }
                    if group.isCollapsed && !filtering { hiddenGroups.insert(group.id) }
                    nodes.append((node, children))
                case let .item(item):
                    // A link or app row matches no workspace filter.
                    if !filtering && item.id != o.excludedItem { nodes.append((node, [])) }
                }
            }

            let isPinned = section.id == .pinned
            let gapHere = o.gap?.section == section.id
            if nodes.isEmpty && filtering { continue }
            if isPinned && nodes.isEmpty && !o.showEmptyPinned && !gapHere { continue }
            // A document section (sidebar-v2) draws its items in its own arrangement (one block row, its
            // region draws the header), then its groups as list rows; collapsed, only the block shows.
            let isDocSection = section.isDocSection
            var docID: String?
            if case let .custom(custom) = section.kind { docID = custom.id }
            let blockHeight = docID.flatMap { o.blockHeights[$0] } ?? 0
            // A band's later runs (`SidebarBandRuns`): the items that follow a group in the document's order, each run
            // in a block row of its own under that group's rows. A collapsed section shows its leading block alone.
            var runs: [String] = []
            if let docID, !o.collapsedDocSections.contains(docID), let later = o.blockRuns[docID] {
                runs = later.filter { (o.blockHeights[$0] ?? 0) > 0 }
            }
            if let docID, o.collapsedDocSections.contains(docID) { nodes = [] }
            let emptyDropZone = docID.map(o.emptyDocSections.contains) == true && !filtering
            if isDocSection && nodes.isEmpty && blockHeight == 0 && !gapHere && !emptyDropZone && runs.isEmpty { continue }

            // A remote group (remote-groups-DESIGN.md slice 4) and the Chief's workspaces are a section of
            // their own in one list too.
            let flat = o.flattensMachines && section.machine != nil && !Self.keepsHeaderInOneList(section)
            // Projects and Recents: a computer whose rows all went to Recents lists nothing here.
            if recents != nil && section.machine != nil && nodes.isEmpty && !gapHere { continue }
            if flat && nodes.isEmpty && !gapHere && (listsAnyMachineRow || shownEmptyMachine) { continue }
            if flat && nodes.isEmpty { shownEmptyMachine = true }
            // A Cloud machine with no workspace (paused, or still connecting) lists nothing in one list, as before it had a header;
            // a remote group the person made keeps its header empty.
            if o.flattensMachines && section.machine?.kind == .cloud && !section.isHostGroup && nodes.isEmpty && !gapHere { continue }
            // Consecutive computers in one list read as one list: no gap. A block brings its own top padding; under
            // it the next row follows by the row spacing, as under any row (Leo 2026-10-21: no gap after the pins).
            if firstSection && blockHeight > 0 { y -= m.topPadding }
            if !firstSection && !(flat && previousWasMachine) && blockHeight == 0 { y += afterBlock ?? m.sectionSpacing }
            firstSection = false
            if let recents, !projectsHeaded, section.machine != nil, !nodes.isEmpty, recents.projectCount > 0 {
                projectsHeaded = true
                Self.appendProjectsHeader(recents, section: section.id, metrics: m, to: &rows, y: &y)
            }
            if section.machine != nil { chats.placePinned(&y) }
            // This section's own rows under its block: its groups, or its empty drop zone (or the drop's gap in the zone's
            // place, so the rows below stay put). Any other gap alone opens right under the block and moves the rows
            // below by exactly `gapShift`.
            let rowsUnderBlock = blockHeight > 0
                && (!nodes.isEmpty || emptyDropZone || !runs.isEmpty)
            // An untitled section emptied by a drag has a 0 pt block and its drop zone (or the gap) alone.
            let endsInZone = isDocSection && nodes.isEmpty && runs.isEmpty && (blockHeight == 0 || rowsUnderBlock)
            afterBlock = endsInZone ? 0 : blockHeight > 0 && nodes.isEmpty && runs.isEmpty ? m.rowSpacing : nil
            // Only a headerless computer joins the next one: rows after a headed section (a remote group,
            // the Chief's) never read as its members.
            previousWasMachine = section.machine != nil && flat
            if let docID, blockHeight > 0 {
                rows.append(SidebarRow(
                    key: .block(docID), y: y, height: blockHeight, section: section.id,
                    group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false,
                    isCollapsed: false, childCount: 0, groupColor: nil
                ))
                y += blockHeight + (rowsUnderBlock ? m.rowSpacing : 0)
            }
            // Headers stay for the pinned area and for one section per
            // computer (`sidebar.groupByComputer`, opt-in), never in one list.
            let showsHeader = !isDocSection && (section.machine == nil || Self.keepsHeaderInOneList(section)
                || (!flat && (machineCount > 1 || o.showsSoleMachineHeader)))
            // The computer a row names in one list (never this Mac), with its
            // status when it cannot connect.
            let machineLabel = Self.machineLabel(section, options: o)
            // Without a header there is nothing to expand it from: a list the
            // old "Projects" header folded shows again.
            let collapsed = showsHeader && section.isCollapsed && !filtering
            if showsHeader {
                rows.append(SidebarRow(
                    key: .section(section.id), y: y, height: m.sectionHeaderHeight, section: section.id,
                    group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false,
                    isCollapsed: collapsed, childCount: nodes.count, groupColor: nil,
                    // A Cloud machine's header says which machine (`keepsHeaderInOneList`), even as the only one.
                    titlesProjects: (section.machine.map { $0.kind != .cloud } ?? false) && machineCount == 1
                ))
                y += m.sectionHeaderHeight + m.rowSpacing
            }
            if collapsed { continue }

            // Each later run draws under the rows of the group its key names. One whose group lists no row here (the
            // drag lifted it, the filter hides it) falls back to the nearest preceding visible top-level group in
            // document order (or the leading block when none precedes it), so the runs keep the document's order even
            // when an earlier group has no run of its own.
            var runsUnder: [String: [String]] = [:] // by top-level group; "": under the leading block
            if !runs.isEmpty {
                let topGroups = Set(nodes.compactMap { entry -> String? in
                    if case let .group(group) = entry.node, group.parent == nil { group.id.rawValue } else { nil }
                })
                var anchorFor: [String: String] = [:]
                var lastShown = ""
                for case let .group(group) in section.nodes where group.parent == nil {
                    let id = group.id.rawValue
                    if topGroups.contains(id) { lastShown = id }
                    anchorFor[id] = lastShown
                }
                var under = ""
                for key in runs {
                    if let group = SidebarBandRuns.group(ofKey: key), let anchor = anchorFor[group] { under = anchor }
                    runsUnder[under, default: []].append(key)
                }
            }
            // The top-level group whose rows are being placed ("": none yet), and the runs placed so far.
            var runGroup = "", placedRuns = Set<String>()
            // Places the runs that follow `runGroup`, before node `index` (the next top-level group, or the end). A
            // drop right after that group opens its gap above them (`gapLeadsRuns`); one before the next group, under.
            func placeRuns(before index: Int) {
                guard let keys = runsUnder[runGroup] else { return }
                if o.gapLeadsRuns { openGapIfNeeded(section: section.id, group: nil, index: index) }
                for key in keys where placedRuns.insert(key).inserted {
                    let height = o.blockHeights[key] ?? 0
                    // A run is no node of its section: its row names the node it sits before, where a group dropped
                    // beside it goes (`SidebarGroupDrag.side`).
                    rows.append(SidebarRow(
                        key: .block(key), y: y, height: height, section: section.id,
                        group: nil, siblingIndex: index, parentIndex: nil, isLastInGroup: false,
                        isCollapsed: false, childCount: 0, groupColor: nil
                    ))
                    y += height + m.rowSpacing
                }
            }
            if nodes.isEmpty, !runs.isEmpty {
                // No group lists here: the runs follow the leading block, as one band. The rows after them follow by
                // the row spacing, as under any block.
                placeRuns(before: 0)
                openGapIfNeeded(section: section.id, group: nil, index: 0)
                afterBlock = 0
                continue
            }

            if nodes.isEmpty {
                if gapHere {
                    openGapIfNeeded(section: section.id, group: nil, index: 0)
                } else if blockHeight == 0 || emptyDropZone {
                    // One plain row: Pinned's "Drop here to pin", or an empty list's blank drop target
                    // (classic shows nothing under an empty list, https://github.com/manaflow-ai/cmux/issues/32728).
                    let emptyHeight = m.emptySectionHeight
                    rows.append(SidebarRow(
                        key: .emptySection(section.id), y: y, height: emptyHeight, section: section.id,
                        group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false,
                        isCollapsed: false, childCount: 0, groupColor: nil
                    ))
                    y += emptyHeight + m.rowSpacing
                }
                continue
            }

            // One node at its model index (drops resolve by it, whatever the drawn order).
            // `tree`: the session tree's depth, chevron and roll-up (`treeRows`).
            // `opensGap` false: the list placed its drop gap by drawn order (`gapEntry`).
            func emit(_ index: Int, _ entry: (node: SidebarNode, children: [SidebarWorkspace]), tree: TreeRow = TreeRow(),
                      opensGap: Bool = true) {
                if opensGap { openGapIfNeeded(section: section.id, group: nil, index: index) }
                switch entry.node {
                case let .workspace(ws):
                    var content = o.rowContent(ws, machine: machineLabel)
                    // A parent of subagents only keeps the chevron `rowContent` gave it.
                    (content.treeDepth, content.treeFold, content.rollUp) = (tree.depth, tree.fold ?? content.treeFold, tree.rollUp)
                    let h = m.height(for: content)
                    rows.append(SidebarRow(
                        key: .workspace(ws.id), y: y, height: h, section: section.id,
                        group: nil, siblingIndex: index, parentIndex: nil, isLastInGroup: false,
                        isCollapsed: false, childCount: 0, groupColor: nil, content: content
                    ))
                    y += h + m.rowSpacing
                case let .item(item):
                    let content = WorkspaceRowContent() // one line, as a compact workspace row
                    let h = m.height(for: content)
                    rows.append(SidebarRow(
                        key: .item(item.id), y: y, height: h, section: section.id,
                        group: nil, siblingIndex: index, parentIndex: nil, isLastInGroup: false,
                        isCollapsed: false, childCount: 0, groupColor: nil, content: content
                    ))
                    y += h + m.rowSpacing
                case let .group(group):
                    Self.appendGroup(group, children: entry.children, index: index, section: section.id,
                                     hasSubgroups: subgroupParents.contains(group.id), filtering: filtering, machine: machineLabel,
                                     options: o, metrics: m, gapHeight: gapHeight, to: &rows, y: &y, gapY: &gapY)
                }
            }
            // Group by Folder lists groups, document items and every folder's rows as they are: no Done fold, no row limit.
            func isGroup(_ entry: (node: SidebarNode, children: [SidebarWorkspace])) -> Bool {
                if case .workspace = entry.node { false } else { true }
            }

            let byFolder = o.groupsByFolder && section.machine != nil && machineCount == 1 && !filtering
            guard byFolder else {
                let fold = SidebarDoneFoldID(section: section.id, group: nil)
                let tree = Self.treeRows(nodes.map { $0.node }, tree: o.sessionTree, filtering: filtering)
                let treeRow = Dictionary(tree.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
                let isPinnedBand = section.id == .pinned || section.id == .custom(SidebarDocStore.pinnedSection)
                let drawn = isPinnedBand
                    ? tree.map { ($0.index, $0.depth) }
                    : Self.foldingDone(tree.map { ($0.index, $0.depth) },
                                       workspace: { if case let .workspace(ws) = nodes[$0].node { ws } else { nil } }, fold: fold,
                                       limits: { !isGroup(nodes[$0]) }, options: o)
                let foldedGap = Self.gapEntry(drawn, gap: o.gap, section: section.id, group: nil, count: nodes.count)
                if !runs.isEmpty { placeRuns(before: 0) }
                for (index, depth) in drawn {
                    // The next top-level group of a band: the runs that follow the one before it draw first.
                    if !runs.isEmpty, index >= 0, case let .group(group) = nodes[index].node, group.parent == nil {
                        placeRuns(before: index)
                        runGroup = group.id.rawValue
                    }
                    if index == foldedGap, let gap = o.gap { openGapIfNeeded(section: section.id, group: nil, index: gap.index) }
                    guard index < 0 else {
                        emit(index, nodes[index], tree: treeRow[index] ?? TreeRow(index: index, depth: depth), opensGap: foldedGap == nil)
                        continue
                    }
                    Self.appendFold(index, fold, count: depth, parent: nil, color: nil, last: false, options: o, to: &rows, y: &y, metrics: m)
                }
                if foldedGap == Self.gapAtEnd, let gap = o.gap { openGapIfNeeded(section: section.id, group: nil, index: gap.index) }
                if !runs.isEmpty { placeRuns(before: nodes.count) }
                // A band that ends in a run is followed by the row spacing, as under any block. A band of the top region
                // (the pinned range) is, whatever it ends in: after a pinned group's rows the list stood a section gap off.
                if case let .block(key)? = rows.last?.key, placedRuns.contains(key) { afterBlock = 0 }
                if section.isTopBand { afterBlock = 0 }
                openGapIfNeeded(section: section.id, group: nil, index: nodes.count)
                continue
            }
            // Group by Folder: groups as they were, then a header per folder
            // over its loose rows, folders in first-seen order, "no folder" last. With
            // `sidebar.folderlessUngrouped` the "no folder" rows draw with no header.
            for (index, entry) in nodes.enumerated() where isGroup(entry) { emit(index, entry) }
            let (folders, members) = Self.folderBuckets(nodes.map(\.node))
            for folder in folders {
                let indices = members[folder] ?? []
                if !(folder.isEmpty && o.grouping.folderlessUngrouped) {
                    rows.append(SidebarRow(
                        key: .folder(section.id, folder), y: y, height: m.groupHeaderHeight, section: section.id,
                        group: nil, siblingIndex: 0, parentIndex: nil, isLastInGroup: false,
                        isCollapsed: false, childCount: indices.count, groupColor: nil
                    ))
                    y += m.groupHeaderHeight + m.rowSpacing
                }
                guard !o.settled.isEmpty else {
                    for index in indices { emit(index, nodes[index]) }
                    continue
                }
                // Settled chats (`sidebar.settleFinished`) fold at the end of their project's rows. Only them: a
                // folder keeps its Done and archived rows, and every row, as it always did.
                var settling = o
                (settling.foldsDone, settling.foldsArchived, settling.rowLimit) = (false, false, 0)
                let fold = SidebarDoneFoldID(section: section.id, group: nil, kind: .settled, folder: folder)
                let drawn = Self.foldingDone(indices.map { ($0, 0) }, workspace: { if case let .workspace(ws) = nodes[$0].node { ws } else { nil } },
                                             fold: fold, options: settling)
                for (index, depth) in drawn {
                    guard index < 0 else { emit(index, nodes[index]); continue }
                    Self.appendFold(index, fold, count: depth, parent: nil, color: nil, last: false, options: o, to: &rows, y: &y, metrics: m)
                }
            }
            openGapIfNeeded(section: section.id, group: nil, index: nodes.count)
        }
        placeRecents()
        chats.placeEarlier(&y)
        y += m.bottomPadding
        var layout = SidebarLayout(
            rows: rows, totalHeight: y, gapY: gapY,
            gapHeight: gapY == nil ? 0 : gapHeight,
            gapShift: gapY == nil ? 0 : gapHeight + m.rowSpacing
        )
        layout.rowSpacing = m.rowSpacing
        (layout.pinnedChatsY, layout.earlierChatsY) = (chats.pinnedY, chats.earlierY)
        SidebarPerfCounters.add(.layoutRows, rows.count)
        return layout
    }
}
