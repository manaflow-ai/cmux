import CmuxNextCompat
import Foundation

/// Which loose workspace rows one structural set took out, moved or added (`SidebarModel.setSections`): what the
/// `sidebar_sections` rules answer for the set's changed windows, checked against how often the sections list each row.
extension SidebarModel {
    /// Whether `sections` list workspace `id` once (a scan that stops at a second listing; no index is built).
    static func listsOnce(_ id: WorkspaceID, in sections: [SidebarSection]) -> Bool {
        var seen = 0
        for section in sections {
            for node in section.nodes {
                switch node {
                case let .workspace(ws): if ws.id == id { seen += 1 }
                case let .group(group):
                    for ws in group.workspaces where ws.id == id {
                        seen += 1
                        if seen > 1 { return false }
                    }
                case .item: break
                }
                if seen > 1 { return false }
            }
        }
        return seen == 1
    }

    /// The one loose workspace row `next` takes out of the stored sections, or moves, with nothing else changed: the
    /// section the removal leaves, the row's old node index, its workspace, and for a move its section and node in
    /// `next`. Nil for any other change, or for a workspace listed more than once (another listing would take its row).
    func looseRemoval(_ pair: RustSidebarSections.Pair)
        -> (section: SidebarSection, node: Int, workspace: SidebarWorkspace, before: SidebarSection,
            insertion: (section: SidebarSection, node: Int, before: SidebarSection?)?)? {
        let (old, next) = (pair.old, pair.new)
        // `old` is the stored sections: their row index, when one is built, answers how often they list a workspace.
        let listsOnce = { [rowIndex] (id: WorkspaceID) in rowIndex.map { $0.paths(of: id).count == 1 } ?? Self.listsOnce(id, in: old) }
        if let gone = SidebarSection.looseRemoval(pair), case let .workspace(ws) = old[gone.section].nodes[gone.node],
           listsOnce(ws.id) {
            return (next[gone.section], gone.node, ws, old[gone.section], nil)
        }
        guard let move = SidebarSection.looseMove(pair),
              case let .workspace(ws) = old[move.removal.section].nodes[move.removal.node],
              listsOnce(ws.id) else { return nil }
        // A move to another section adds the row to that section as it was; in its own section, to the removal's.
        let target = move.insertion.section == move.removal.section ? nil : old[move.insertion.section]
        return (move.middle[move.removal.section], move.removal.node, ws, old[move.removal.section],
                (next[move.insertion.section], move.insertion.node, target))
    }

    /// The loose rows `next` takes out of the stored sections and adds, per changed section, when nothing else changed
    /// and each such workspace is listed once: taken out where it was listed, added where it was not, or both for a
    /// move to another section. Nil for any other change. A walk of the changed sections' nodes and the row index.
    func looseEdits(_ pair: RustSidebarSections.Pair) -> [SidebarLooseEdits.Section]? {
        let (old, next) = (pair.old, pair.new)
        guard let edits = SidebarSection.looseEdits(pair) else { return nil }
        var gone: Set<WorkspaceID> = [], added: Set<WorkspaceID> = []
        var sections: [SidebarLooseEdits.Section] = []
        for edit in edits {
            var removed: [SidebarWorkspace] = []
            for k in edit.removed {
                guard case let .workspace(ws) = old[edit.section].nodes[k], listedPaths(of: ws.id).count == 1,
                      gone.insert(ws.id).inserted else { return nil }
                removed.append(ws)
            }
            for k in edit.inserted {
                guard case let .workspace(ws) = next[edit.section].nodes[k], added.insert(ws.id).inserted else { return nil }
            }
            sections.append(SidebarLooseEdits.Section(section: next[edit.section], removedNodes: edit.removed, removed: removed,
                                                    insertedNodes: edit.inserted, before: old[edit.section]))
        }
        // An added workspace is new to the list, or one this set takes out of its other place (a move).
        for id in added where !gone.contains(id) { guard listedPaths(of: id).isEmpty else { return nil } }
        return sections
    }

    /// Keeps the last set's one-row close or move (`rowRemoval`) good over a row patch written in place since: its
    /// sections are the stored ones again, which hold the patched rows, and its `content` is the revision of that write.
    /// A notification moves its workspace to the top and then changes that row (unread, the notification's text) before
    /// the list shows the move; the patch voided the record, and the list laid every row out for one moved row, once
    /// for each finished turn. A patch moves no row, so the record's places hold. `before`: `contentRevision` before
    /// the write; a record that was not current then stays as it is. `storedSections`: the rows after it.
    func carryRowRemoval(from before: UInt64, in storedSections: [SidebarSection]) {
        guard let removal = rowRemoval, removal.to == sectionsRevision, removal.content == before else { return }
        let stored = { (id: SectionID) in storedSections.first { $0.id == id } }
        var insertion = removal.insertion
        if let moved = insertion {
            guard let section = stored(moved.section.id), section.nodes.count == moved.section.nodes.count else { return rowRemoval = nil }
            insertion = SidebarRowInsertion(from: moved.from, to: moved.to, content: contentRevision, section: section, node: moved.node,
                                            before: moved.before)
        }
        // In its own section a move's removal is that section without the row, which no stored section is: the list
        // writes the insertion's section over it. A close's, and a move's to another section, is the stored one.
        var section = removal.section
        if insertion?.section.id != section.id {
            guard let now = stored(section.id), now.nodes.count == section.nodes.count else { return rowRemoval = nil }
            section = now
        }
        rowRemoval = SidebarRowRemoval(from: removal.from, to: removal.to, content: contentRevision, section: section, node: removal.node,
                                       workspace: removal.workspace, insertion: insertion, before: removal.before)
    }
}
