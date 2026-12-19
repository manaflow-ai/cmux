import AppKit

/// The reload that lays out only the groups whose members changed (`SidebarListView.spliceDelta`), behind a switch:
/// `CMUX_NEXT_SIDEBAR_RELOAD_DELTA=1` in the app's environment turns it on for every list, and it is off by default.
/// Off, a reload, a row patch and a fold do exactly what they did before. Each list holds its own (`reloadDelta`).
struct SidebarReloadDelta {
    /// What the app's environment asks for, read once.
    static let asked = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_RELOAD_DELTA"] == "1"
    /// Whether this list reloads by delta: the environment's word, or a test's for its own list.
    var isOn = SidebarReloadDelta.asked
}

// A reload no row record covers laid out every listed row and took every row cache again: one chat tab in five in a
// 1,500-workspace session (a chat created or moved inside a group), and every change that waited for the pointer or a
// scroll, since the list then shows a layout more than one set old. Here the list compares the sections it drew with
// the sections the model holds now (`SidebarSectionDelta`): when they differ only in groups' members, each of those
// groups is laid out again in its rows' place by `make`'s own function (`SidebarSectionDelta.relay`), the caches take
// those groups alone, and the apply reads its change from the rows that came and went. Any other difference, and any
// state or layout mode whose rows depend on more than the group, is refused with a counted reason
// (`reload_delta_refused@<reason>`) and the list lays out in full as before.
extension SidebarListViewComponents {
    /// The shown layout with the groups whose members changed laid out again, the rows that came, went and moved, and
    /// the options it was laid out with; the list's row caches take the change. Nil (nothing changed) with the switch
    /// off, or when the delta is refused.
    func spliceDelta() -> (layout: SidebarLayout, splice: SidebarListSplice, options: SidebarLayoutOptions)? {
        guard reloadDelta.isOn else { return nil }
        var refusal = ""
        let change = SidebarPerfCounters.timed(.reloadDeltaNanoseconds) { deltaLayout(refusal: &refusal) }
        if change == nil { SidebarPerfCounters.addDeltaRefusal(refusal) } else { SidebarPerfCounters.add(.listReloadsDelta) }
        return change
    }

    private func deltaLayout(refusal: inout String) -> (layout: SidebarLayout, splice: SidebarListSplice, options: SidebarLayoutOptions)? {
        func refuse(_ reason: String) -> (layout: SidebarLayout, splice: SidebarListSplice, options: SidebarLayoutOptions)? {
            refusal = reason
            return nil
        }
        // The states that keep every splice off, and a layout whose rows' places the delta does not move.
        guard drag == nil, settling == nil, landing == nil, external == nil, leaving.isEmpty else { return refuse("drag") }
        guard spacePages.entering == nil else { return refuse("space_shown") }
        // A row's new height waits with the full layout it changes (`patchRows`): the same base.
        guard let base = spliceBase ?? pendingHeights?.base else { return refuse("no_base") }
        if let shown = spacePages.shownMetrics, shown != metrics { return refuse("metrics") }
        guard displayed.gapY == nil, displayed.pinnedChatsY == nil, displayed.earlierChatsY == nil else { return refuse("gap_or_chats") }
        let delta: SidebarSectionDelta
        switch SidebarSectionDelta.from(sections, to: listSections) {
        case let .success(found): delta = found
        case let .failure(why): return refuse(why.rawValue)
        }
        SidebarPerfCounters.add(.deltaNodesRead, delta.work.copies + delta.work.compared)
        // Nothing differs: this reload was asked for another reason, which only the full layout is known to show.
        guard !delta.groups.isEmpty else { return refuse("no_change") }
        let o = options(includeGap: true)
        var (now, then) = (o, base.options)
        (now.activeWorkspaceID, then.activeWorkspaceID) = (nil, nil)
        guard now == then else { return refuse("options") }
        // Layouts whose rows are not their section's nodes in place: a filter, Group by Status, Projects and Recents.
        guard !o.hidesWorkspaces, o.filterMatches == nil, !o.grouping.byStatus, !SidebarLayout.drawsRecents(o), o.gap == nil,
              o.excludedGroup == nil, o.excludedItem == nil, o.excludedWorkspaces.isEmpty else { return refuse("layout_mode") }
        var removed = Set<WorkspaceID>(), added = Set<WorkspaceID>(), touched = Set<WorkspaceID>()
        var addedCount = 0
        for change in delta.groups {
            let was = Set(change.before.workspaces.map(\.id)), are = Set(change.after.workspaces.map(\.id))
            guard are.count == change.after.workspaces.count else { return refuse("listed_twice") }
            let new = are.subtracting(was)
            removed.formUnion(was.subtracting(are))
            added.formUnion(new)
            addedCount += new.count
            touched.formUnion(was)
            touched.formUnion(new)
        }
        // A member new to its group is new to the list, or one this change takes out of another group (a move). A
        // workspace two lists hold draws once, by the first (`listingEachWorkspaceOnce`): the full layout places it.
        guard added.count == addedCount, added.allSatisfy({ removed.contains($0) || workspaces[$0] == nil }) else { return refuse("listed_twice") }
        // The selection may move with the change (a created chat, a close's successor). Inside the groups laid out again
        // it is read again; anywhere else it must move no row, both ways.
        guard keepsRows(selecting: base.options.activeWorkspaceID, spliced: touched, o),
              keepsRows(selecting: o.activeWorkspaceID, spliced: touched, o) else { return refuse("selection") }
        let hidesArchived = SidebarLayout.hidesArchived(o)
        var layout = displayed
        var gone: [SidebarRowKey] = [], came: [SidebarRowKey] = [], moved: [SidebarRowKey] = []
        for change in delta.groups {
            // A group of one member named as the group draws that member's row and no header (`soleMember`).
            guard !Self.mayStandAlone(change.before), !Self.mayStandAlone(change.after) else { return refuse("sole_member") }
            // Archived rows left out (`withoutArchived`): whether a group stays then depends on its rows and on the
            // groups above it. Only a group with a live row before and after, no archived one, under no archived group.
            if hidesArchived, !keepsPlaceWithoutArchived(change) { return refuse("archived") }
            let subgroups = (groupSubtrees[change.after.id]?.count ?? 1) > 1
            // No header drawn: a collapsed group or section above hides the group, before and after. Its caches change.
            guard let keys = SidebarSectionDelta.relay(change.after, in: change.section, hasSubgroups: subgroups, metrics: metrics,
                                                        options: o, in: &layout) else { continue }
            let places = Dictionary(keys.after.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            let drawn = Set(keys.before)
            var last = -1
            for key in keys.before {
                guard let place = places[key] else { gone.append(key); continue }
                if place < last { moved.append(key) } else { last = place }
            }
            came += keys.after.filter { !drawn.contains($0) }
        }
        // A row one group lost and another took is one row that moved.
        let across = Set(gone).intersection(came)
        if !across.isEmpty {
            (gone, came) = (gone.filter { !across.contains($0) }, came.filter { !across.contains($0) })
            moved += across
        }
        // The rows whose new content changed their height, outside the groups laid out again (`spliceHeights`).
        if let pending = pendingHeights {
            let m = metrics.resolved(for: o)
            for (key, content) in pending.rows {
                if case let .workspace(id) = key, touched.contains(id) { continue }
                guard let at = layout.position(of: key) else { return refuse("height_of_no_row") }
                layout.resizeRow(at: at, to: m.height(for: content), content: content)
                SidebarPerfCounters.add(.layoutRows)
            }
        }
        // Nothing is refused past here: the caches take the changed groups.
        let created = added.subtracting(removed)
        for section in delta.sections { sections[section.id] = section }
        for change in delta.groups {
            groups[change.after.id] = change.after
            for ws in change.after.workspaces { workspaces[ws.id] = ws }
        }
        for id in removed.subtracting(added) { workspaces[id] = nil }
        var splice = SidebarListSplice(inserted: came, removed: gone, moved: moved)
        // The apply opens a splice's added rows as workspaces new to the model. A row that came otherwise (a fold's
        // "Done (N)" row, a member a fold or a row limit showed again) is found by the apply's own walk, as before.
        splice.walks = !came.allSatisfy { if case let .workspace(id) = $0 { created.contains(id) } else { false } }
        return (layout, splice, o)
    }

    /// A group's fold was spliced into the shown layout and the row caches took it (`foldGroup`): the model's section
    /// when the list showed the model, the list's own copy with the fold over rows of an earlier set (`drawsEarlierSet`).
    /// When the list showed the model before the fold, the layout the splices start from follows the fold. Otherwise (a
    /// change still held, a set not shown yet) the delta starts from no layout, and the next reload lays out in full, as
    /// it does with the switch off.
    func deltaFollowsFold() {
        guard reloadDelta.isOn else { return }
        let (before, now) = (model.sectionsRevision &- 1, model.sectionsRevision)
        if let base = spliceBase { spliceBase = base.revision == before ? (now, base.options) : nil }
        if let base = pendingHeights?.base { pendingHeights?.base = base.revision == before ? (now, base.options) : nil }
    }

    /// Whether `group` may draw as its one member's row with no header (`SidebarLayout.soleMember`, read without the
    /// rows it shows): one workspace, no other member, named as the group.
    private static func mayStandAlone(_ group: SidebarGroup) -> Bool {
        group.workspaces.count == 1 && group.items.isEmpty && SidebarLayout.names(group, group.workspaces[0].title)
    }

    /// Whether the changed group keeps its place and its members in a layout that leaves archived rows out
    /// (`SidebarLayout.withoutArchived`), before and after, whatever the selection: it and every group above it are
    /// not archived, and it holds a row before and after, none archived. Pinned keeps its rows as they are.
    private func keepsPlaceWithoutArchived(_ change: SidebarSectionDelta.GroupChange) -> Bool {
        let section = change.section.id
        if section == .pinned || section == .custom(SidebarDocStore.pinnedSection) { return true }
        for group in [change.before, change.after] {
            guard !group.isArchived, !group.workspaces.isEmpty || !group.items.isEmpty,
                  !group.workspaces.contains(where: \.isArchived), !group.items.contains(where: \.item.isArchived) else { return false }
        }
        var parent = change.after.parent
        var seen: Set<GroupID> = [change.after.id]
        while let id = parent, seen.insert(id).inserted {
            guard let above = groups[id], !above.isArchived else { return false }
            parent = above.parent
        }
        return true
    }
}
