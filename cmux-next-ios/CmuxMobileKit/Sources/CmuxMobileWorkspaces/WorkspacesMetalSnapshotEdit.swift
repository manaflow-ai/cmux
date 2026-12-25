// The Metal Workspaces list's snapshot after a fold or a splice, as the rows that came, went or changed.
#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation

extension WorkspacesMetalSnapshotBuilder {
    /// The edit from the sections shown (`before`) to `after` (the same sections, by id and order) for a model patched
    /// from the shown one whose rows came or went (`WorkspacesListRowReuse.structural`: a fold, a splice): the rows the
    /// two differ by, found by walking both lists of ids side by side (a string compare each, no row made, no look-up),
    /// and the rows of `changed` (the model's patched items) converted again. Every other row is the one drawn.
    ///
    /// At a place where the lists differ, an id new to the list (`shown` is false) comes in; a shown id the model no
    /// longer has, or one of `changed`, goes (a changed one comes back where `after` has it); an id of `changed` that
    /// `after` has there comes in. Nil when the lists differ any other way (an unchanged row moved), the sections are not
    /// the same, the minute turned since the rows were converted, or a changed row was never converted: the caller
    /// builds the whole snapshot. A fold of 10 at n5000 walked and looked up all 5000 rows (0.9 ms of `ws.metal.snap`).
    func edit(from before: [ListSectionIDs], to after: [ListSectionIDs], items: WorkspacesListItems, now: Date,
              changed: Set<String>, shown: (String) -> Bool) -> ListEdit? {
        guard before.count == after.count, rowsMinute == now else { return nil }
        var edit = ListEdit()
        var removed = Set<String>()
        var inserted = Set<String>()
        // New first rows of their sections, and old first rows no longer first: their room above changes.
        var spacings: [String: Double] = [:]
        var place = 0
        for (sectionIndex, (old, new)) in zip(before, after).enumerated() {
            guard old.id == new.id else { return nil }
            defer { place += new.items.count }
            let spacing = sectionIndex > 0 ? Double(WorkspacesListController.sectionSpacing) : 0
            if sectionIndex > 0, old.items.first != new.items.first {
                if let first = new.items.first { spacings[first] = spacing }
                if let first = old.items.first { spacings[first] = 0 }
            }
            // The same array (a section the model did not touch): nothing to walk.
            if old.items == new.items { continue }
            let a = old.items, b = new.items
            var i = 0, j = 0
            func insert(_ id: String, at index: Int) -> Bool {
                guard let item = items[id] else { return false }
                let near = window.map { $0.contains(place + index) } ?? true
                edit.inserted.append(ListEdit.Insert(
                    section: sectionIndex, index: index,
                    row: row(id, item: item, section: new.id, spacing: index == 0 ? spacing : 0, now: now, compare: true,
                             near: near)))
                inserted.insert(id)
                rowsSnapshotted += 1
                return true
            }
            func remove(_ id: String) {
                edit.removed.append(id)
                removed.insert(id)
            }
            while i < a.count || j < b.count {
                if i < a.count, j < b.count, a[i] == b[j] {
                    i += 1
                    j += 1
                    idsCompared += 1
                    continue
                }
                if j < b.count, !shown(b[j]) {
                    guard insert(b[j], at: j) else { return nil }
                    j += 1
                } else if i < a.count, items[a[i]] == nil || changed.contains(a[i]) {
                    remove(a[i])
                    i += 1
                } else if j < b.count, changed.contains(b[j]) {
                    guard insert(b[j], at: j) else { return nil }
                    j += 1
                } else {
                    return nil
                }
            }
        }
        // A row that came back went from where it was (a move); one that went and never came back is gone.
        for id in inserted where shown(id) && !removed.contains(id) { return nil }
        // Changed where they stand, and rows whose room above changed: converted again, as a patch does (`patch`).
        var redo = changed
        for id in spacings.keys { redo.insert(id) }
        for id in redo where !removed.contains(id) && !inserted.contains(id) && shown(id) {
            guard let item = items[id], let old = converted[id] else { return nil }
            let spacing = spacings[id] ?? old.spacing
            rowsSnapshotted += 1
            if old.isPending {
                let row = row(id, item: item, section: nil, spacing: spacing, now: now, compare: true, near: false)
                if row.contentHash != old.row.contentHash || row.isDraggable != old.row.isDraggable { edit.changed.append(row) }
                continue
            }
            guard old.minute == (item.isRow ? now : .distantPast) else { return nil }
            let row = row(id, item: item, section: nil, spacing: spacing, now: now, compare: true)
            if row.contentHash != old.row.contentHash || row.isDraggable != old.row.isDraggable
                || row.acceptsInto != old.row.acceptsInto {
                edit.changed.append(row)
            }
        }
        // The last snapshot's rows are no longer all the ones drawn: the next one walks the engine's (`drawnSections`).
        if drawnSections == nil { lastSections = [] }
        // Items the model no longer has, once they are a quarter more than it holds (as `snapshot` drops them).
        let rows = place
        if converted.count > rows + max(64, rows / 4) {
            let kept = Set(after.lazy.flatMap(\.items))
            converted = converted.filter { kept.contains($0.key) }
        }
        return edit
    }
}
#endif
