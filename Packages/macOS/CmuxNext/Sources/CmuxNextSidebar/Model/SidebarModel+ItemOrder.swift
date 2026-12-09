public import CmuxNextDesign

extension SidebarModel {
    /// This sidebar's destinations in shown order (``SidebarItemOrder``): the
    /// top region's visible items (hidden, missing and suppressed apps' items
    /// skipped), then the list's selectable rows in drawn order (the sidebar's
    /// own row layout, so collapsed sections and rows the filter hides are not
    /// stops). A collapsed group is one stop; an empty one is none. The rows are
    /// laid out with the list's own row options (`rowOptions`): a workspace folded
    /// into a "Done (N)" row or hidden behind "Show N more" is no stop until its
    /// fold opens (Leo 2026-11-07: Cmd-1…7 next to a group "messes things up a ton").
    ///
    /// Made once per change of what it reads (`SidebarItemOrderInputs`), so
    /// a Cmd-1…9 or Cmd-Ctrl-[ / ] press costs a key compare, not a layout
    /// of every row. The selected hidden agent session is part of the drawn order.
    public var itemOrder: SidebarItemOrder {
        let inputs = SidebarItemOrderInputs(self)
        if let cached = itemOrderCache, cached.inputs == inputs { return cached.order }
        let order = makeItemOrder()
        itemOrderCache = (inputs, order)
        return order
    }

    /// The item `offset` steps from `selected` (Cmd-Ctrl-] is +1). A workspace with no stop of its own (folded into
    /// "Done (N)", behind "Show N more", in the closed Archive) steps to the stops drawn around it when selected: that
    /// one lays the list out with it active, as the list does on every selection. Any other selection steps in the
    /// order's own sequence, a key compare, so repeated presses walk every stop once: a row an opened fold lists at
    /// its end steps from there even though, selected, it draws in its place (a walk from where it draws would come
    /// back to it forever).
    public func step(from selected: SidebarItem?, by offset: Int, _ settings: SidebarNavigationSettings) -> SidebarItem? {
        let order = itemOrder
        guard case .workspace(let id)? = selected, order.stop(for: selected) == nil,
              let ws = workspace(id), !ws.rowState.isPending else {
            return order.step(from: selected, by: offset, settings)
        }
        return order.step(from: selected, by: offset, settings, place: drawnPlace(of: id, in: order))
    }

    /// Where `id` draws among `order.rows` when it is the active workspace: the index after the last stop drawn
    /// before it. Nil when the list draws it nowhere even then (a member of a collapsed parent's subgroup), or when
    /// the reducer refuses (the step then goes on from the order's own sequence). Rust `sidebar_item_order`
    /// `drawn_place`, over the stops laid out with it active (`make`).
    private func drawnPlace(of id: WorkspaceID, in order: SidebarItemOrder) -> Int? {
        var source = orderSource()
        source.options.activeWorkspaceID = id
        guard let drawn = RustSidebarItemOrder.make(orderRequest(source)) else { return nil }
        return RustSidebarItemOrder.drawnPlace(of: id, orderRows: order.rows, drawn: drawn.rows)
    }

    /// Rust `sidebar_item_order` `make`: the stops among the laid-out rows and the band items before the list. An
    /// empty order (no Cmd-1...9, no step) when the reducer refuses.
    private func makeItemOrder() -> SidebarItemOrder {
        RustSidebarItemOrder.make(orderRequest(orderSource())) ?? SidebarItemOrder(topItems: [], rows: [])
    }

    /// What the order lays out: the top items, the blocks they draw in, and the list's row options.
    private struct OrderSource {
        var top: [LayoutItem]
        var inBlock: [String: [LayoutItem]]
        var listed: Set<String>
        var options: SidebarLayoutOptions
    }

    private func orderSource() -> OrderSource {
        // An anchored client item (Channels after Home) is a stop at its place, placed among the shown items as
        // the band draws it (a hidden Home is no anchor); other client items are not stops.
        let hidden = SidebarItemInfo.hiddenItems(in: layout.sections, infos: itemInfo)
        let shown = layout.sections(in: .top, room: activeProfileID?.rawValue).presenting(hidingItems: hidden, apps: suppressedApps)
        let placed = placingTransientItems(in: shown, anchoredOnly: true).map { section in
            switch SidebarPinnedState.workspaceRenderMode(for: section.id, usesDocument: docDrag != nil) {
            case .unifiedListRows:
                var section = section
                section.items.removeAll { $0.ref.kind == LayoutItemRef.workspaceKind }
                return section
            case .blockItems:
                return section
            }
        }
        let top = placed.flatMap(\.items).filter { item in
            let info = itemInfo[item.id]
            return info?.isHidden != true && info?.isMissing != true && !suppressedApps.contains(item.owningAppID ?? "")
        }
        // As the list draws its rows, without the selection: the active workspace keeps its place in a fold when the
        // list draws it, but it is no stop of its own, so no number moves when it is selected.
        var options = rowOptions() // hidesWorkspaces stays off: Cmd-1…9 reach workspaces with the Projects list hidden
        // Every project is a stop, past the first five too: the order ignores the projects list's Show more.
        options.openShowMore.insert(.projects)
        // The session tree moves a started workspace under its parent: the numbers follow the drawn order.
        options.sessionTree = SidebarSessionTree.shared.drawn(keeping: keptStartedRows)?.shape
        // The sidebar document draws its sections in the list: a block's items are stops where the block draws.
        let listed = Set(sections.compactMap { section -> String? in if case let .custom(custom) = section.kind { custom.id } else { nil } })
        // A client item belongs to the section it is placed in (a remote chat under Home), not to no section:
        // else it would be a band stop ahead of the block's Home and take Cmd-1.
        var inBlock = Dictionary(grouping: top, by: { item in placed.first { $0.items.contains(item) }?.id.rawValue ?? "" })
        // A band whose groups sit between its items draws one block per run (`SidebarBandRuns`): a run's items are
        // stops where its block draws, under the group it follows.
        var blocks = listed
        for (id, band) in SidebarBandRuns.cut(placed.filter { listed.contains($0.id.rawValue) }, orders: bandOrders, groups: bandGroups).bands {
            let items = inBlock[id] ?? []
            for run in band.runs {
                let drawn = Set(run.items)
                inBlock[run.key] = items.filter { drawn.contains($0.id.rawValue) }
            }
            blocks.formUnion(band.laterKeys)
            options.blockRuns[id] = band.laterKeys
        }
        for id in blocks { options.blockHeights[id] = 1 }
        options.collapsedDocSections = Set(collapsedLayoutSections.map(\.rawValue))
        return OrderSource(top: top, inBlock: inBlock, listed: blocks, options: options)
    }

    /// The list laid out as it draws, and what the rules read of it: the row keys, the selectable workspaces, the
    /// collapsed blocks, each drawn group's collapse and members, and the band items and the blocks they draw in.
    private func orderRequest(_ source: OrderSource) -> RustSidebarItemOrder.Make {
        var rows: [RustSidebarItemOrder.RowKey] = []
        var groups: [String: RustSidebarItemOrder.Group] = [:]
        for row in SidebarLayout.make(sections: sections, metrics: .standard, options: source.options).rows {
            guard let key = RustSidebarItemOrder.RowKey(row.key) else { continue }
            rows.append(key)
            if case let .group(id) = row.key, groups[id.rawValue] == nil, let group = group(id) {
                groups[id.rawValue] = .init(collapsed: group.isCollapsed, members: group.isCollapsed ? group.workspaces.map(\.id.rawValue) : [])
            }
        }
        return RustSidebarItemOrder.Make(
            rows: rows, selectable: selectableWorkspaces.map(\.id.rawValue), collapsed_blocks: collapsedLayoutSections.map(\.rawValue),
            groups: groups, top: source.top.map(\.id.rawValue), in_block: source.inBlock.mapValues { $0.map(\.id.rawValue) },
            listed: Array(source.listed))
    }
}

/// Everything `itemOrder` reads. Row content patches (status, title) keep
/// `sectionsRevision`, and they move no row while no filter is set (with a
/// filter a patch is a structural set), so the revision stands for the rows.
/// Unchanged values compare by storage identity, so a hit is O(1).
nonisolated struct SidebarItemOrderInputs: Equatable, Sendable {
    var sectionsRevision: UInt64
    var filterText: String
    var layout: SidebarLayoutDocument
    var itemInfo: [LayoutItemID: SidebarItemInfo]
    var room: ProfileKey?
    var suppressedApps: Set<String>
    var transientTopItems: [SidebarTransientItem]
    var grouping: SidebarGrouping
    var collapsedLayoutSections: Set<LayoutSectionID>
    var rowLimit: Int
    var settlesFinished: Bool
    var foldsDone: Bool
    var openDoneFolds: Set<SidebarDoneFoldID>
    var openShowMore: Set<SidebarDoneFoldID>
    var treeShape: SidebarSessionTreeState?
    var usesDocument: Bool

    @MainActor init(_ model: SidebarModel) {
        sectionsRevision = model.observedSectionsRevision
        filterText = model.filterText
        layout = model.layout
        itemInfo = model.itemInfo
        room = model.activeProfileID
        suppressedApps = model.suppressedApps
        transientTopItems = model.transientTopItems
        grouping = model.grouping
        collapsedLayoutSections = model.collapsedLayoutSections
        rowLimit = SidebarTunables.rowLimit
        settlesFinished = model.settlesFinished
        foldsDone = model.foldsDone
        (openDoneFolds, openShowMore) = (model.openDoneFolds, model.openShowMore)
        treeShape = SidebarSessionTree.shared.drawn(keeping: model.keptStartedRows)?.shape
        usesDocument = model.docDrag != nil
    }
}
