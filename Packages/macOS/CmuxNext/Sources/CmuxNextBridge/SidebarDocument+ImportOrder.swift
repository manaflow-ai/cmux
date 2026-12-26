public import CmuxNextDaemon
import CmuxNextSidebar

extension SidebarDocument {
    /// Puts what an import made at the end of its machine's list, in the import's order: `workspaces` in that order,
    /// each of the import's new groups (`groups`) where its first workspace is, the ones left empty last.
    ///
    /// The daemon forms a group made with no place first, above the person's own rows, and an import makes its groups
    /// before their workspaces. The document is the one order of rows and groups, so one move there says the whole
    /// order. A workspace in a group the import did not make stays in it, and so does anything pinned.
    public func placeImported(_ workspaces: [WorkspaceModel], session: String?, groups: [WorkspaceGroupID]) async {
        guard let store else { return }
        await store.settled()
        let records = store.records
        let made = groups.compactMap { records.groupItem(personal: $0.rawValue) }, isMade = Set(made)
        // Every row once, by its workspace: a large import looks up each of its own here.
        let placed = Dictionary(records.items.values.compactMap { item in item.body.workspace.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
        var rows: [String: [String]] = [:]
        var seen: Set<String> = []
        func add(_ row: SidebarDocItem) {
            guard row.section.hasPrefix(SidebarDocStore.machineSectionPrefix), seen.insert(row.id).inserted else { return }
            rows[row.section, default: []].append(row.id)
        }
        for workspace in workspaces {
            guard let ref = SidebarDocSections.ref(of: workspace, session: session), let item = placed[ref] else { continue }
            guard let parent = item.parent else { add(item); continue }
            if isMade.contains(parent), let group = records.items[parent] { add(group) }
        }
        for id in made { if let group = records.items[id] { add(group) } }
        store.automatically {
            for (section, items) in rows {
                store.send(ops: [["op": "move", "items": items, "to": SidebarDocTarget(section: section).jsonObject]],
                           title: SidebarDocStore.moveTitle, undoable: false)
            }
        }
        await store.settled()
    }
}
