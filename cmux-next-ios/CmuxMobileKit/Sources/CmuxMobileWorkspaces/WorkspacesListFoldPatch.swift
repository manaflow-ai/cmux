import CmuxMobileDesign
import CmuxMobileModel
import Foundation

/// The Metal list's whole model after Collapse / Expand Workspace Group: the folded run's rows leave the model, or an
/// opened run's come in after its header, and the header is made again. Every other item, row model and key is the
/// last model's, so the list keeps every other row (its identity and its drawn content) and draws the change alone.
///
/// A fold rebuilt the whole model, 5000 rows at n5000: `ws.model` 59 ms over the list bench's 14 folds against the
/// UIKit list's 9 (it models a few pages), most of it `ws.model.rows` (41 ms; list bench, 2026-12-24).
enum WorkspacesListFoldPatch {
    /// What a patch changed: the items made again (an opened run's rows, each folded header), and the rows made.
    struct Change {
        var items: Set<String> = []
        var rowsMade = 0
    }

    /// Folds or opens, in `model`'s "recent" section, each run of `sections` with a changed row (`changed`) whose
    /// header shows another fold than its group now has. `row` makes an opened run's rows. Nil when the model is not
    /// the one a whole build made of these runs before the fold (a header or a run's rows not where they would be,
    /// a window that is not the whole list), or when a changed row's group has no run in Recent (every member needs
    /// you: its header is an empty group's, read from the Mac's groups): the caller builds it whole.
    @MainActor
    static func apply(to model: inout WorkspacesListModel, sections: [RecentSection], changed: Set<String>,
                      workspace: (String) -> Workspace?, row: (Workspace) -> WorkspaceRowModel) -> Change? {
        guard !model.hasMore, model.rowsBefore == 0, model.rowsAfter == 0,
              let recent = model.sections.firstIndex(where: { $0.id == "recent" }) else { return nil }
        var runs: Set<String> = []
        for section in sections { if let group = section.group { runs.insert("\(section.macID)\u{1F}\(group.id)") } }
        for id in changed {
            guard let ws = workspace(id) else { continue }
            if let group = ws.group, !runs.contains("\(ws.macID)\u{1F}\(group.id)") { return nil }
        }
        // Taken out while it changes: the last model holds the same array, so it is copied once, not per edit.
        var keys = model.sections[recent].items
        model.sections[recent].items = []
        var change = Change()
        var rowsShown = 0
        var from = keys.startIndex
        for section in sections {
            guard let group = section.group, let first = section.workspaces.first, changed.contains(first.id) else { continue }
            let headerKey = "group.\(section.id)"
            guard case let .group(header)? = model.items[headerKey],
                  let at = keys[from...].firstIndex(of: headerKey) else { return nil }
            from = at + 1
            guard header.group != group else { continue }
            // Only its fold: any other change of a group (its name, its color) builds the inbox whole.
            guard WorkspaceInbox.onlyFoldDiffers(header.group, group), header.count == section.workspaces.count else { return nil }
            if header.group.isCollapsed != group.isCollapsed {
                let ids = section.workspaces.map { WorkspacesListModel.rowID($0.id) }
                if group.isCollapsed {
                    let end = from + ids.count
                    guard end <= keys.endIndex, keys[from..<end].elementsEqual(ids) else { return nil }
                    keys.removeSubrange(from..<end)
                    for id in ids { model.items[id] = nil }
                    rowsShown -= ids.count
                } else {
                    for (ws, id) in zip(section.workspaces, ids) {
                        guard model.items[id] == nil else { return nil }
                        model.items[id] = .row(row(ws))
                        change.items.insert(id)
                    }
                    keys.insert(contentsOf: ids, at: from)
                    from += ids.count
                    rowsShown += ids.count
                    change.rowsMade += ids.count
                }
            }
            var folded = header
            folded.group = group
            model.items[headerKey] = .group(folded)
            change.items.insert(headerKey)
        }
        model.sections[recent].items = keys
        if model.pageWindow != nil {
            model.rowsHeld += rowsShown
            #if DEBUG
            model.pageBreaks = ListApplyProbe.shared.phase("ws.model.pages") { pageBreaks(model) }
            #else
            model.pageBreaks = pageBreaks(model)
            #endif
        }
        return change
    }

    /// The first row of each page after the first, as a build marks them (`WorkspacesListPages.mark`): a page counts
    /// workspaces, a collapsed group's among them, so a fold moves no workspace's place, only which rows draw. A page's
    /// break is its first drawn row (one inside a folded group has none).
    static func pageBreaks(_ model: WorkspacesListModel) -> [String] {
        let size = WorkspacesListPages.size
        var breaks: [String] = []
        var place = 0
        var next = size
        for section in model.sections {
            for key in section.items {
                switch key.utf8.first ?? 0 {
                case UInt8(ascii: "w"):
                    if place >= next {
                        breaks.append(key)
                        next = (place / size + 1) * size
                    }
                    place += 1
                case UInt8(ascii: "g"):
                    if case let .group(header)? = model.items[key], header.group.isCollapsed { place += header.count }
                default:
                    break
                }
            }
        }
        return breaks
    }
}

#if DEBUG
/// The last list model each Workspaces list made (by its model's memo), for tests that compare a patched model with
/// the one a whole build makes.
@MainActor
enum WorkspacesListModelProbe {
    static var keeps = false
    static private(set) var models: [ObjectIdentifier: WorkspacesListModel] = [:]

    static func note(_ model: WorkspacesListModel, by list: AnyObject) {
        if keeps { models[ObjectIdentifier(list)] = model }
    }

    /// A list that went: its memo's address may be the next list's.
    static func forget(_ list: ObjectIdentifier) {
        models[list] = nil
    }

    static func reset() {
        models = [:]
    }
}
#endif
