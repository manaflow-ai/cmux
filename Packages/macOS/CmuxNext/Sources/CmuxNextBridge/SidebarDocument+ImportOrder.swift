public import CmuxNextDaemon
import CmuxNextSidebar

extension SidebarDocument {
    /// Puts the row an import just made at the end of its machine's list: `workspace`, or `group` when it is in one.
    ///
    /// An import calls this for each ungrouped workspace and each group's first member as it goes, so its rows stand in
    /// its own order, below the person's, at every moment. A run cut off anywhere leaves that much in order, and the run
    /// that finishes it only adds below: it never moves a row an earlier run made, so whatever the person moved or made
    /// since stays where it is. A pinned row stays in Pinned.
    ///
    /// `group` is the caller's word, not read from the document: on a busy Mac the document trails the group write, still
    /// shows the workspace loose, and moving that row took it out of its group (#89876).
    public func placeLast(_ workspace: WorkspaceModel, in group: WorkspaceGroupID?, session: String?) async {
        guard let store else { return }
        if group != nil { store.refresh() } // the daemon's own document: it has the group, and whether it is pinned
        await store.settled()
        let records = store.records
        let item: SidebarDocItem?
        if let group {
            item = records.groupItem(personal: group.rawValue).flatMap { records.items[$0] }
        } else {
            guard let ref = SidebarDocSections.ref(of: workspace, session: session) else { return }
            item = store.shown?.items[ref].flatMap { records.items[$0] } ?? records.item(for: ref)
        }
        guard let row = item, row.parent == nil, row.section.hasPrefix(SidebarDocStore.machineSectionPrefix) else { return }
        store.automatically {
            store.send(ops: [["op": "move", "items": [row.id], "to": SidebarDocTarget(section: row.section).jsonObject]],
                       title: SidebarDocStore.moveTitle, undoable: false)
        }
        await store.settled()
    }

    /// Puts those of an import's groups that got no workspace after everything it made, in the import's order.
    public func placeLast(emptyOf groups: [WorkspaceGroupID]) async {
        guard let store, !groups.isEmpty else { return }
        await store.settled()
        let records = store.records
        let filled = Set(records.items.values.compactMap(\.parent))
        let rows = groups.compactMap { records.groupItem(personal: $0.rawValue) }.filter { !filled.contains($0) }.compactMap { records.items[$0] }
        store.automatically {
            for (section, items) in Dictionary(grouping: rows, by: \.section) where section.hasPrefix(SidebarDocStore.machineSectionPrefix) {
                store.send(ops: [["op": "move", "items": items.map(\.id), "to": SidebarDocTarget(section: section).jsonObject]],
                           title: SidebarDocStore.moveTitle, undoable: false)
            }
        }
        await store.settled()
    }
}
