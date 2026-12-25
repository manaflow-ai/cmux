import CoreGraphics
import Foundation

/// The rows that came, went or changed between the list's snapshot and the next, in the same sections: what a fold
/// (a group's rows going or coming under its header) or a splice (a row put in, taken out or moved) is, for
/// `ListLayoutEngine.apply(_ edit:animated:options:)`. A moved row is removed and inserted.
public struct ListEdit: Sendable {
    public struct Insert: Sendable {
        /// The section's index in the snapshot.
        public var section: Int
        /// The row's index among its section's rows after the edit.
        public var index: Int
        public var row: ListRow

        public init(section: Int, index: Int, row: ListRow) {
            (self.section, self.index, self.row) = (section, index, row)
        }
    }

    /// Rows taken out, by id.
    public var removed: [String]
    /// Rows put in, at their places after the edit.
    public var inserted: [Insert]
    /// Rows (or section headers) whose content changed where they stand, by id.
    public var changed: [ListRow]

    public init(removed: [String] = [], inserted: [Insert] = [], changed: [ListRow] = []) {
        (self.removed, self.inserted, self.changed) = (removed, inserted, changed)
    }

    public var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && changed.isEmpty }

    /// `snapshot` with the edit made, reading every row (a whole apply's snapshot). Nil when the edit does not fit it: a
    /// row it removes or changes is not there, a row it inserts is there and not removed, or a place is out of range.
    public func applied(to snapshot: ListSnapshot) -> ListSnapshot? {
        var sections = snapshot.sections
        let gone = Set(removed)
        guard gone.count == removed.count else { return nil }
        var found = 0
        var present = Set<String>()
        for index in sections.indices {
            if let header = sections[index].header { present.insert(header.id) }
            let before = sections[index].rows.count
            for row in sections[index].rows { present.insert(row.id) }
            if !gone.isEmpty { sections[index].rows.removeAll { gone.contains($0.id) } }
            found += before - sections[index].rows.count
        }
        guard found == gone.count else { return nil }
        var added = Set<String>()
        for insert in inserted.sorted(by: { ($0.section, $0.index) < ($1.section, $1.index) }) {
            guard sections.indices.contains(insert.section), insert.index <= sections[insert.section].rows.count,
                  !present.contains(insert.row.id) || gone.contains(insert.row.id),
                  added.insert(insert.row.id).inserted else { return nil }
            sections[insert.section].rows.insert(insert.row, at: insert.index)
        }
        var changes: [String: ListRow] = [:]
        for row in changed {
            guard present.contains(row.id), !gone.contains(row.id), !added.contains(row.id) else { return nil }
            changes[row.id] = row
        }
        if !changes.isEmpty {
            for index in sections.indices {
                if let header = sections[index].header, let row = changes[header.id] { sections[index].header = row }
                for at in sections[index].rows.indices {
                    if let row = changes[sections[index].rows[at].id] { sections[index].rows[at] = row }
                }
            }
        }
        return ListSnapshot(sections: sections)
    }
}

extension ListLayoutEngine {
    /// Shows the snapshot `edit` makes of the one shown, as `apply(_:animated:options:)` would show it (the same rows,
    /// heights, offset and motion), touching only the rows that came, went or changed: their places in `items`, the
    /// index by id and the heights, in O(rows edited + blocks), and no other row is read. A whole apply flattened,
    /// indexed and measured all 5000 rows for a fold of 10 (1.2 ms of `ws.metal.apply` per fold at n5000).
    ///
    /// Applied whole, as `apply` of the edited snapshot, when an edit's own path would not show what that apply shows
    /// in every case: a drag or a drop under way, additive motion (`ListMotion.additive`, the fold bands), no width yet,
    /// or a collapsed section edited. False, with nothing changed, when the edit does not fit the snapshot shown
    /// (`ListEdit.applied(to:)` is nil): apply a snapshot instead.
    @discardableResult
    public func apply(_ edit: ListEdit, animated: Bool, options: ListApplyOptions = ListApplyOptions()) -> Bool {
        guard let plan = editPlan(edit) else {
            guard let whole = edit.applied(to: snapshot) else { return false }
            apply(whole, animated: animated, options: options)
            return true
        }
        let start = startApply(options)
        counters.editsApplied += 1
        counters.rowsApplied += edit.removed.count + edit.inserted.count + edit.changed.count
        let indexed = indexByID.writes

        // What the rows leaving or changing were (a moved row comes back; a changed row's height may stand).
        var old: [String: (index: Int, row: ListRow, height: Double)] = [:]
        for removal in plan.removals { old[removal.id] = (removal.flat, items[removal.flat].row, geometry.heights.height(removal.flat)) }
        for row in edit.changed {
            guard let index = indexByID[row.id] else { continue }
            old[row.id] = (index, items[index].row, geometry.heights.height(index))
        }

        // As a whole apply: rows gone are no longer selected or hovered (before the new rows' heights read their state).
        if !plan.gone.isEmpty {
            if selection.contains(where: { plan.gone.contains($0) }) { selection.subtract(plan.gone) }
            if let hovered = hoveredID, plan.gone.contains(hovered) { hoveredID = nil }
        }

        // Out, from the last place up, a run of a section's rows at a time.
        var at = plan.removals.count
        while at > 0 {
            var first = at - 1
            let last = plan.removals[first]
            while first > 0, plan.removals[first - 1].section == last.section,
                  plan.removals[first - 1].flat == plan.removals[first].flat - 1 { first -= 1 }
            let run = plan.removals[first].flat...last.flat
            let local = plan.removals[first].local...last.local
            indexByID.remove(Range(run), ids: plan.removals[first..<at].map { $0.id })
            items.removeSubrange(run)
            geometry.heights.remove(Range(run))
            snapshot.sections[last.section].rows.removeSubrange(local)
            at = first
        }
        // In, from the first place down, a run at a time.
        at = 0
        while at < plan.inserts.count {
            var end = at + 1
            while end < plan.inserts.count, plan.inserts[end].insert.section == plan.inserts[at].insert.section,
                  plan.inserts[end].flat == plan.inserts[end - 1].flat + 1 { end += 1 }
            let run = plan.inserts[at..<end]
            let section = run[run.startIndex].insert.section
            let sectionID = snapshot.sections[section].id
            let rows = run.map { $0.insert.row }
            let flat = run[run.startIndex].flat
            items.insert(contentsOf: rows.map { ListItem(row: $0, sectionIndex: section, sectionID: sectionID, isHeader: false) },
                         at: flat)
            snapshot.sections[section].rows.insert(contentsOf: rows, at: run[run.startIndex].insert.index)
            geometry.heights.insert(rows.map { row in
                height(for: row) { old[row.id].map { (contentHash: $0.row.contentHash, height: $0.height) } }
            }, at: flat)
            indexByID.insert(rows.map { $0.id }, at: flat, order: items)
            at = end
        }
        sectionRowStarts = Self.rowStarts(of: snapshot)
        // Changed where they stand: a new content keeps no height of the old one (laid out again on screen, below).
        for row in edit.changed {
            guard let index = indexByID[row.id] else { continue }
            let section = items[index].sectionIndex
            items[index].row = row
            if items[index].isHeader {
                snapshot.sections[section].header = row
            } else {
                snapshot.sections[section].rows[index - sectionRowStarts[section]] = row
            }
            if let was = old[row.id], was.row.contentHash != row.contentHash {
                geometry.heights.set(index, height(for: row) { nil })
            }
        }
        counters.rowsIndexed += indexByID.writes - indexed
        geometry.drag = nil

        // A row's index before the edit: a moved or changed row's as it was, a kept row's from its index now (less the
        // rows put in before it, plus the rows taken out before it then); a new row has none.
        let removedFlats = plan.removals.map { $0.flat }
        let insertedFlats = plan.inserts.map { $0.flat }
        let fresh = plan.fresh
        func oldIndex(_ id: String) -> Int? {
            if let was = old[id] { return was.index }
            guard !fresh.contains(id), let index = indexByID[id] else { return nil }
            var low = 0, high = insertedFlats.count
            while low < high {
                let mid = (low + high) / 2
                if insertedFlats[mid] < index { low = mid + 1 } else { high = mid }
            }
            var position = index - low
            for removed in removedFlats {
                if removed <= position { position += 1 } else { break }
            }
            return position
        }
        finishApply(start, animated: animated, options: options, oldIndex: oldIndex,
                    oldRow: { id in
                        if let was = old[id] { return was.row }
                        guard !fresh.contains(id), let index = self.indexByID[id] else { return nil }
                        return self.items[index].row
                    },
                    whole: nil)
        return true
    }

    /// An edit's places in the list shown: each removed row's (ascending), each inserted row's after the edit
    /// (ascending). Nil when the edit is applied whole instead (`apply(_ edit:)`) or does not fit.
    private struct EditPlan {
        var removals: [(id: String, flat: Int, section: Int, local: Int)] = []
        var inserts: [(insert: ListEdit.Insert, flat: Int)] = []
        /// Ids the list no longer has.
        var gone: Set<String> = []
        /// Ids new to the list.
        var fresh: Set<String> = []
    }

    private func editPlan(_ edit: ListEdit) -> EditPlan? {
        guard !motion.additive, drag == nil, settle == nil, width > 0 else { return nil }
        let sections = snapshot.sections
        guard sectionRowStarts.count == sections.count else { return nil }
        var plan = EditPlan()
        var removedIDs = Set<String>()
        var counts = sections.map(\.rows.count)
        for id in edit.removed {
            guard removedIDs.insert(id).inserted, let flat = indexByID[id], !items[flat].isHeader else { return nil }
            let section = items[flat].sectionIndex
            guard !sections[section].isCollapsed else { return nil }
            plan.removals.append((id, flat, section, flat - sectionRowStarts[section]))
            counts[section] -= 1
        }
        plan.removals.sort { $0.flat < $1.flat }
        var insertedIDs = Set<String>()
        for insert in edit.inserted {
            guard sections.indices.contains(insert.section), !sections[insert.section].isCollapsed,
                  insertedIDs.insert(insert.row.id).inserted,
                  !indexByID.contains(insert.row.id) || removedIDs.contains(insert.row.id) else { return nil }
            counts[insert.section] += 1
        }
        // Each section's first row after the edit, and each insert's place.
        var starts: [Int] = []
        starts.reserveCapacity(sections.count)
        var flat = 0
        for (index, section) in sections.enumerated() {
            if section.header != nil { flat += 1 }
            starts.append(flat)
            // A collapsed section's rows are not in `items` (`rowStarts(of:)`); an edit there is applied whole (above).
            if !section.isCollapsed { flat += counts[index] }
        }
        let ordered = edit.inserted.sorted { ($0.section, $0.index) < ($1.section, $1.index) }
        for (offset, insert) in ordered.enumerated() {
            guard insert.index >= 0, insert.index < counts[insert.section] else { return nil }
            if offset > 0, ordered[offset - 1].section == insert.section, ordered[offset - 1].index == insert.index { return nil }
            plan.inserts.append((insert, starts[insert.section] + insert.index))
        }
        for row in edit.changed {
            guard let index = indexByID[row.id], !removedIDs.contains(row.id), !insertedIDs.contains(row.id),
                  !sections[items[index].sectionIndex].isCollapsed || items[index].isHeader else { return nil }
        }
        plan.gone = removedIDs.subtracting(insertedIDs)
        plan.fresh = insertedIDs.subtracting(removedIDs)
        return plan
    }
}
