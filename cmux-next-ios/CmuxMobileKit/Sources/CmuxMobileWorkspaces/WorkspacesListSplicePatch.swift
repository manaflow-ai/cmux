import CmuxMobileModel
import Foundation

/// The Metal list's whole model after the store spliced a few rows in and out (a Mac's tree with a workspace more or
/// less, `RowSplice`): those rows leave their places and come in at their new ones, the group headers whose runs
/// changed are made again, and every other key, item and row model is the last model's. The list keeps every other
/// row and draws the change alone.
///
/// Each such tree built the whole model, 5000 rows looked at and 5000 items written: `ws.model` 95 ms over the list
/// bench's 40 inserts and removes at n5000 against the UIKit list's 14, which models a few pages (2026-12-24).
enum WorkspacesListSplicePatch {
    /// Rows a splice places: more builds whole (each is found by a walk of the list's keys).
    static let limit = 16

    /// Splices into `model` the rows of `inbox` in `placed` (rows that came, changed or are modelled again: each taken
    /// out and put back where `inbox` has it) and takes out `removed`. `runEnds` are modelled again in place. `row`
    /// makes a row, `header` a group run's header. Nil when the result is not the model a whole build of `inbox`
    /// makes (a row in a Mac's fold, a run that came or went, an empty group's header, a window that is not the whole
    /// list): the caller builds it whole.
    @MainActor
    static func apply(to model: inout WorkspacesListModel, inbox: WorkspaceInbox, placed: Set<String>, removed: Set<String>,
                      runEnds: Set<String>, row: (Workspace) -> WorkspaceRowModel,
                      header: (RecentSection, MacWorkspaceGroup) -> WorkspaceGroupHeaderModel) -> WorkspacesListFoldPatch.Change? {
        let moving = placed.union(removed)
        guard moving.count <= limit, !model.hasMore, model.rowsBefore == 0, model.rowsAfter == 0,
              let recent = model.sections.firstIndex(where: { $0.id == "recent" }) else { return nil }
        var change = WorkspacesListFoldPatch.Change()
        // Every moving row leaves the model; the ones listed come back below.
        var keys = model.sections[recent].items
        model.sections[recent].items = []
        for id in moving {
            let key = WorkspacesListModel.rowID(id)
            if let at = keys.firstIndex(of: key) { keys.remove(at: at) }
            model.items[key] = nil
        }
        func make(_ ws: Workspace) {
            let key = WorkspacesListModel.rowID(ws.id)
            model.items[key] = .row(row(ws))
            change.items.insert(key)
            change.rowsMade += 1
        }
        // Needs You and Pinned are few: their keys are made again from the inbox's lists.
        for (id, list) in [("needs", inbox.needsYou), ("pinned", inbox.pinned)] {
            let at = model.sections.firstIndex { $0.id == id }
            guard (at != nil) == !list.isEmpty else { return nil }
            guard let at else { continue }
            let titled = model.sections[at].items.first?.hasPrefix("title.") == true
            var sectionKeys: [String] = titled ? [model.sections[at].items[0]] : []
            sectionKeys.reserveCapacity(list.count + 1)
            for ws in list {
                let key = WorkspacesListModel.rowID(ws.id)
                if moving.contains(ws.id) {
                    make(ws)
                } else if model.items[key] == nil {
                    return nil
                }
                sectionKeys.append(key)
            }
            model.sections[at].items = sectionKeys
        }
        // Recent: each placed row of it goes where the inbox has it, in its order, after the row before it in its
        // run, after its run's header, or after the run before.
        var places: [(index: Int, ws: Workspace)] = []
        for id in placed {
            if let index = inbox.recent.firstIndex(where: { $0.id == id }) { places.append((index, inbox.recent[index])) }
        }
        places.sort { $0.index < $1.index }
        let sections = inbox.recentSections
        var section = 0
        var start = 0
        for (index, ws) in places {
            while section < sections.count, start + sections[section].workspaces.count <= index {
                start += sections[section].workspaces.count
                section += 1
            }
            guard section < sections.count else { return nil }
            let run = sections[section]
            if run.group?.isCollapsed == true { continue }
            let offset = index - start
            let position: Int
            if offset > 0 {
                guard let before = keys.firstIndex(of: WorkspacesListModel.rowID(run.workspaces[offset - 1].id)) else { return nil }
                position = before + 1
            } else if run.group != nil {
                guard let headerAt = keys.firstIndex(of: "group.\(run.id)") else { return nil }
                position = headerAt + 1
            } else if section > 0 {
                let previous = sections[section - 1]
                let last = previous.group?.isCollapsed == true ? "group.\(previous.id)"
                    : WorkspacesListModel.rowID(previous.workspaces[previous.workspaces.count - 1].id)
                guard let lastAt = keys.firstIndex(of: last) else { return nil }
                position = lastAt + 1
            } else {
                position = keys.first == "title.recent" ? 1 : 0
            }
            keys.insert(WorkspacesListModel.rowID(ws.id), at: position)
            make(ws)
        }
        // The keys must be the runs the inbox has, each header where its run starts: a run that came or went, or an
        // empty group's header, builds whole. A header whose run changed (its count, its first row) is made again.
        var at = keys.first == "title.recent" ? 1 : 0
        for run in sections {
            if let group = run.group {
                let key = "group.\(run.id)"
                guard at < keys.count, keys[at] == key, case let .group(shown)? = model.items[key] else { return nil }
                let now = header(run, group)
                if now != shown {
                    model.items[key] = .group(now)
                    change.items.insert(key)
                }
                at += 1
                if group.isCollapsed { continue }
            }
            let end = at + run.workspaces.count
            guard end <= keys.count else { return nil }
            for offset in at..<end where keys[offset].utf8.first != UInt8(ascii: "w") { return nil }
            at = end
        }
        guard at == keys.count else { return nil }
        model.sections[recent].items = keys
        for id in runEnds where !moving.contains(id) {
            if case .row? = model.items[WorkspacesListModel.rowID(id)], let ws = inbox.workspace(id) { make(ws) }
        }
        // A moving row the inbox no longer lists anywhere it can be shown (a Mac's fold) builds whole.
        for id in placed where model.items[WorkspacesListModel.rowID(id)] == nil {
            guard let ws = inbox.workspace(id), ws.group?.isCollapsed == true,
                  inbox.recent.contains(where: { $0.id == id }) else { return nil }
        }
        if model.pageWindow != nil {
            model.rowsHeld = rowsDrawn(model)
            model.pageBreaks = WorkspacesListFoldPatch.pageBreaks(model)
        }
        return change
    }

    /// The rows the model draws (`WorkspacesListModel.rowsHeld` of the whole list).
    static func rowsDrawn(_ model: WorkspacesListModel) -> Int {
        var rows = 0
        for section in model.sections {
            for key in section.items where key.utf8.first == UInt8(ascii: "w") { rows += 1 }
        }
        return rows
    }
}
