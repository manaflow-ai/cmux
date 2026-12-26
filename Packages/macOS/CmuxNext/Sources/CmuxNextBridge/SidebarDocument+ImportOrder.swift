public import CmuxNextDaemon
import CmuxNextSidebar

extension SidebarDocument {
    /// Puts the row an import just made at the end of its machine's list: `workspace`, or its group when it is in one.
    ///
    /// An import calls this for each ungrouped workspace and each group's first member as it goes, so its rows stand in
    /// its own order, below the person's, at every moment. A run cut off anywhere leaves that much in order, and the run
    /// that finishes it only adds below: it never moves a row an earlier run made, so whatever the person moved or made
    /// since stays where it is. A pinned row stays in Pinned.
    public func placeLast(_ workspace: WorkspaceModel, session: String?) async {
        guard let store, let ref = SidebarDocSections.ref(of: workspace, session: session) else { return }
        await store.settled()
        let records = store.records
        guard let item = store.shown?.items[ref].flatMap({ records.items[$0] }) ?? records.item(for: ref),
              let row = item.parent.map({ records.items[$0] }) ?? item, row.section.hasPrefix(SidebarDocStore.machineSectionPrefix) else { return }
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
