@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import Testing

/// A list shaped as the phone's Workspaces list (sections with no header rows: Pinned, then Recent with each group's
/// header as a row and its members under it unless it is folded, then the loose rows), its folds, splices and changes
/// made as edits (`ListEdit`) and as the whole snapshot they make, side by side.
@MainActor
struct EditListModel {
    struct Group {
        var id: String
        var members: [ListFixture.Workspace]
        var collapsed: Bool
    }

    var pinned: [ListFixture.Workspace]
    var groups: [Group]
    var loose: [ListFixture.Workspace]
    var serial = 0

    init(_ fixture: ListFixture) {
        pinned = fixture.workspaces.filter(\.pinned)
        groups = fixture.groups.map { group in
            Group(id: group.id, members: fixture.workspaces.filter { !$0.pinned && $0.groupID == group.id }, collapsed: group.collapsed)
        }.filter { !$0.members.isEmpty }
        loose = fixture.workspaces.filter { !$0.pinned && $0.groupID == nil }
    }

    func header(_ group: Group) -> ListRow {
        var shown = ListFixture.Group(id: group.id, name: "group \(group.id)", tint: 1, collapsed: group.collapsed)
        shown.collapsed = group.collapsed
        return ListRow(id: "group:\(group.id)", kind: ListFixture.RowKind.groupHeader,
                       content: ListFixture.GroupHeader(group: shown, count: group.members.count), acceptsInto: true)
    }

    static func row(_ workspace: ListFixture.Workspace, depth: Int = 0) -> ListRow {
        ListRow(id: workspace.id, kind: ListFixture.RowKind.workspace, content: workspace, depth: depth)
    }

    var snapshot: ListSnapshot {
        var recent: [ListRow] = []
        for group in groups {
            recent.append(header(group))
            if !group.collapsed { recent += group.members.map { Self.row($0, depth: 1) } }
        }
        recent += loose.map { Self.row($0) }
        return ListSnapshot(sections: [ListSection(id: "pinned", rows: pinned.map { Self.row($0) }),
                                       ListSection(id: "recent", rows: recent)])
    }

    /// The edit from `before` to the model's snapshot: `removed`, `inserted` (found in the new snapshot) and `changed`.
    func edit(removed: [String], inserted: [String], changed: [String]) -> ListEdit {
        let after = snapshot
        var edit = ListEdit(removed: removed)
        for id in inserted {
            for (section, rows) in after.sections.map(\.rows).enumerated() {
                if let index = rows.firstIndex(where: { $0.id == id }) {
                    edit.inserted.append(ListEdit.Insert(section: section, index: index, row: rows[index]))
                }
            }
        }
        for id in changed {
            if let row = after.sections.flatMap(\.rows).first(where: { $0.id == id }) { edit.changed.append(row) }
        }
        return edit
    }

    mutating func fresh() -> ListFixture.Workspace {
        serial += 1
        return ListFixture.Workspace(id: "new\(serial)", title: "new row \(serial)", detail: serial % 2 == 0 ? "main" : "",
                                     groupID: nil, pinned: false, unread: serial % 3, status: .idle, symbol: "terminal")
    }

    /// Collapses or opens group `index`: its members go or come under its header, which changes.
    mutating func fold(_ index: Int) -> ListEdit {
        groups[index].collapsed.toggle()
        let ids = groups[index].members.map(\.id)
        let header = "group:\(groups[index].id)"
        return groups[index].collapsed ? edit(removed: ids, inserted: [], changed: [header])
            : edit(removed: [], inserted: ids, changed: [header])
    }

    /// One random fold, splice or change, made to the model; its edit.
    mutating func randomStep(_ rng: inout SplitMix) -> ListEdit {
        func pick(_ bound: Int) -> Int { Int(rng.next() % UInt64(max(1, bound))) }
        switch pick(7) {
        case 0, 1:
            return fold(pick(groups.count))
        case 2:
            // A row comes: in Pinned, among the loose rows, or in an open group (its header's count changes).
            let row = fresh()
            switch pick(3) {
            case 0:
                pinned.insert(row, at: pick(pinned.count + 1))
                return edit(removed: [], inserted: [row.id], changed: [])
            case 1:
                loose.insert(row, at: pick(loose.count + 1))
                return edit(removed: [], inserted: [row.id], changed: [])
            default:
                let g = pick(groups.count)
                groups[g].members.insert(row, at: pick(groups[g].members.count + 1))
                return edit(removed: [], inserted: groups[g].collapsed ? [] : [row.id], changed: ["group:\(groups[g].id)"])
            }
        case 3:
            // A row goes.
            if pick(2) == 0, !pinned.isEmpty {
                let row = pinned.remove(at: pick(pinned.count))
                return edit(removed: [row.id], inserted: [], changed: [])
            }
            if !loose.isEmpty {
                let row = loose.remove(at: pick(loose.count))
                return edit(removed: [row.id], inserted: [], changed: [])
            }
            return edit(removed: [], inserted: [], changed: [])
        case 4:
            // A row moves, made again: from the loose rows to Pinned or back.
            if pick(2) == 0, !loose.isEmpty {
                var row = loose.remove(at: pick(loose.count))
                row.title += " pinned"
                pinned.insert(row, at: pick(pinned.count + 1))
                return edit(removed: [row.id], inserted: [row.id], changed: [])
            }
            if !pinned.isEmpty {
                let row = pinned.remove(at: pick(pinned.count))
                loose.insert(row, at: pick(loose.count + 1))
                return edit(removed: [row.id], inserted: [row.id], changed: [])
            }
            return edit(removed: [], inserted: [], changed: [])
        default:
            // Rows change where they stand (a new title can take another line).
            var changed: [String] = []
            for _ in 0..<(1 + pick(3)) {
                if pick(2) == 0, !loose.isEmpty {
                    let i = pick(loose.count), seed = pick(1000)
                    loose[i].title = ListFixture.title(seed, &rng)
                    loose[i].detail = pick(2) == 0 ? "" : "main"
                    changed.append(loose[i].id)
                } else {
                    let g = pick(groups.count)
                    guard !groups[g].members.isEmpty, !groups[g].collapsed else { continue }
                    let i = pick(groups[g].members.count), seed = pick(1000)
                    groups[g].members[i].title = ListFixture.title(seed, &rng)
                    changed.append(groups[g].members[i].id)
                }
            }
            return edit(removed: [], inserted: [], changed: Array(Set(changed)))
        }
    }
}

@MainActor
@Suite struct ListEditApplyTests {
    static var motion: ListMotion {
        var motion = ListMotion.default
        let batch = ListCurve.spring(ListSpring(response: 0.3, dampingFraction: 1))
        motion.move = batch
        motion.insert = batch
        motion.remove = batch
        motion.insertOffset = 0
        motion.insertScale = 1
        motion.removeOffset = 0
        return motion
    }

    static func engine(_ snapshot: ListSnapshot, motion: ListMotion? = nil) -> ListLayoutEngine {
        let engine = ListLayoutEngine(presenter: ListFixturePresenter(), motion: motion ?? Self.motion)
        engine.backgroundLayout = false
        engine.setViewport(width: 260, height: 600, scale: 2)
        engine.apply(snapshot, animated: false)
        _ = engine.frame(at: 1)
        return engine
    }

    /// Two engines show the same list: rows, contents, slots, content height, offset, selection, and the snapshot.
    static func expectSame(_ a: ListLayoutEngine, _ b: ListLayoutEngine, _ step: String) {
        #expect(a.items.map(\.row.id) == b.items.map(\.row.id), "\(step): rows")
        #expect(a.items.map(\.row.contentHash) == b.items.map(\.row.contentHash), "\(step): contents")
        #expect(a.items.map(\.sectionIndex) == b.items.map(\.sectionIndex), "\(step): sections")
        #expect(a.snapshot.sections.map { $0.rows.map(\.id) } == b.snapshot.sections.map { $0.rows.map(\.id) }, "\(step): snapshot")
        #expect(a.snapshot.sections.map { $0.rows.map(\.contentHash) } == b.snapshot.sections.map { $0.rows.map(\.contentHash) },
                "\(step): snapshot contents")
        #expect(abs(a.contentHeight - b.contentHeight) < 1e-6, "\(step): content height \(a.contentHeight) \(b.contentHeight)")
        #expect(abs(a.offset - b.offset) < 1e-6, "\(step): offset \(a.offset) \(b.offset)")
        #expect(a.selection == b.selection, "\(step): selection")
        guard a.items.count == b.items.count else { return }
        var slots = 0
        for index in a.items.indices {
            guard let x = a.slotFrame(index), let y = b.slotFrame(index) else { continue }
            if abs(x.minY - y.minY) > 1e-6 || abs(x.height - y.height) > 1e-9 { slots += 1 }
        }
        #expect(slots == 0, "\(step): \(slots) slots differ")
        for (index, item) in a.items.enumerated() where b.index(of: item.row.id) != index {
            Issue.record("\(step): \(item.row.id) at \(String(describing: b.index(of: item.row.id))), not \(index)")
            break
        }
    }

    /// One drawn row: what it is (its id, index or ghost, its moving parts) and where and how it is drawn.
    struct Drawn: Equatable {
        var key: String
        var values: [Double]

        static func == (a: Drawn, b: Drawn) -> Bool {
            a.key == b.key && a.values.count == b.values.count && zip(a.values, b.values).allSatisfy { abs($0 - $1) < 1e-5 }
        }
    }

    /// A frame's rows, in an order of their own (the engine's order of rows mid-move is a dictionary's).
    static func drawn(_ frame: ListFrame) -> [Drawn] {
        frame.rows.map { row in
            let tags = row.overrides.keys.map { "\($0)" }.sorted()
            var values = [Double(row.origin.x), Double(row.origin.y), Double(row.opacity), Double(row.scale)]
            if let clip = row.clip { values += [Double(clip.minY), Double(clip.height)] }
            for tag in tags {
                guard let o = row.overrides.first(where: { "\($0.key)" == tag })?.value else { continue }
                values += [Double(o.dx), Double(o.dy), Double(o.rotation), Double(o.opacity), Double(o.scale)]
            }
            values += row.fadingOut.map { Double($0.opacity) }
            let key = "\(row.id)|\(row.index.map(String.init) ?? "ghost")|\(row.clip != nil)|\(tags)|\(row.fadingOut.count)|\(row.isLifted)"
            return Drawn(key: key, values: values)
        }.sorted { ($0.key, $0.values.first ?? 0, $0.values.count > 1 ? $0.values[1] : 0) < ($1.key, $1.values.first ?? 0, $1.values.count > 1 ? $1.values[1] : 0) }
    }

    /// Random folds, opens, rows coming, going and moving, and rows changing in place, animated or not, with a row
    /// selected and at a scrolled offset: an engine shown each change as an edit is in the state an engine shown the
    /// whole snapshot is, and draws the same frames over the change's animation.
    @Test(arguments: [(UInt64(3), 600), (UInt64(11), 600), (UInt64(29), 1500)])
    func anEditShowsWhatTheWholeSnapshotShows(_ seed: UInt64, _ count: Int) {
        var model = EditListModel(ListFixture.make(count: count, seed: seed))
        let whole = Self.engine(model.snapshot)
        let edited = Self.engine(model.snapshot)
        var rng = SplitMix(seed: seed)
        var time = 1.0
        var edits = 0
        for step in 0..<120 {
            switch rng.next() % 6 {
            case 0:
                // Scrolled somewhere (an anchor to keep).
                let offset = Double(rng.next() % UInt64(max(1, Int(whole.contentHeight) - 600)))
                whole.setOffset(offset)
                edited.setOffset(offset)
            case 1:
                // A row selected.
                let rows = whole.lastFrame.rows.filter { $0.index != nil }
                if !rows.isEmpty {
                    let row = rows[Int(rng.next() % UInt64(rows.count))]
                    whole.setSelection([row.id], animated: false)
                    edited.setSelection([row.id], animated: false)
                }
            default:
                break
            }
            time += 0.016
            #expect(Self.drawn(whole.frame(at: time)) == Self.drawn(edited.frame(at: time)), "step \(step): before")
            let before = whole.snapshot
            let edit = model.randomStep(&rng)
            let after = model.snapshot
            #expect(edit.applied(to: before).map { $0.sections.map { $0.rows.map(\.id) } } == after.sections.map { $0.rows.map(\.id) },
                    "step \(step): the edit does not make the model's snapshot")
            let animated = rng.next() % 4 != 0
            let applied = edited.counters.editsApplied
            whole.apply(after, animated: animated)
            #expect(edited.apply(edit, animated: animated), "step \(step): the edit did not fit")
            #expect(edited.counters.editsApplied == applied + 1, "step \(step): applied whole")
            edits += 1
            Self.expectSame(whole, edited, "step \(step)")
            // The change's animation, frame by frame.
            for dt in [0.004, 0.016, 0.033, 0.066, 0.12, 0.2, 0.35, 0.6] {
                let a = Self.drawn(whole.frame(at: time + dt)), b = Self.drawn(edited.frame(at: time + dt))
                #expect(a == b, "step \(step) at +\(dt): \(a.count) rows against \(b.count); first differing: \(String(describing: zip(a, b).first { $0 != $1 }))")
                if a != b { return }
            }
            time += 0.6
            #expect(whole.hasMotion == edited.hasMotion)
            Self.expectSame(whole, edited, "step \(step) after")
        }
        #expect(edits == 120)
    }

    /// Under Reduce Motion and with rows changing mid-animation (an edit while the last one still moves), the same.
    @Test func editsMidAnimationAndUnderReducedMotion() {
        for reduced in [false, true] {
            var motion = Self.motion
            motion.reduced = reduced
            var model = EditListModel(ListFixture.make(count: 400, seed: 5))
            let whole = Self.engine(model.snapshot, motion: motion)
            let edited = Self.engine(model.snapshot, motion: motion)
            var rng = SplitMix(seed: 17)
            var time = 1.0
            for step in 0..<60 {
                let edit = model.randomStep(&rng)
                whole.apply(model.snapshot, animated: true)
                #expect(edited.apply(edit, animated: true))
                Self.expectSame(whole, edited, "reduced \(reduced) step \(step)")
                // The next change comes 50 ms in, before this one has settled.
                time += 0.05
                #expect(Self.drawn(whole.frame(at: time)) == Self.drawn(edited.frame(at: time)), "reduced \(reduced) step \(step)")
            }
        }
    }

    /// A drag under way, or additive motion: the edit is applied whole, and shows the same.
    @Test func aDragOrAdditiveMotionAppliesTheEditWhole() {
        var additive = Self.motion
        additive.additive = true
        var model = EditListModel(ListFixture.make(count: 300, seed: 2))
        let whole = Self.engine(model.snapshot, motion: additive)
        let edited = Self.engine(model.snapshot, motion: additive)
        let edit = model.fold(1)
        whole.apply(model.snapshot, animated: true)
        #expect(edited.apply(edit, animated: true))
        #expect(edited.counters.editsApplied == 0)
        Self.expectSame(whole, edited, "additive")
        #expect(Self.drawn(whole.frame(at: 1.1)) == Self.drawn(edited.frame(at: 1.1)))
    }

    /// An edit that does not fit the rows shown changes nothing.
    @Test func anEditThatDoesNotFitChangesNothing() {
        let model = EditListModel(ListFixture.make(count: 200, seed: 4))
        let engine = Self.engine(model.snapshot)
        let ids = engine.items.map(\.row.id)
        #expect(!engine.apply(ListEdit(removed: ["no such row"]), animated: true))
        let kept = engine.items[3].row
        #expect(!engine.apply(ListEdit(inserted: [ListEdit.Insert(section: 1, index: 0, row: kept)]), animated: true))
        #expect(engine.items.map(\.row.id) == ids)
        #expect(engine.counters.snapshotsApplied == 1)
    }

    /// Below a collapsed section (whose rows are not among the rows shown), an edit lands where the whole snapshot puts
    /// it; an edit inside the collapsed section is applied whole. The edit's places once counted the collapsed rows.
    @Test func anEditBelowACollapsedSectionLandsWhereTheWholeSnapshotPutsIt() throws {
        var model = EditListModel(ListFixture.make(count: 300, seed: 6))
        try #require(model.groups.count >= 2)
        let rows = model.snapshot.sections[1].rows.filter { $0.kind == ListFixture.RowKind.workspace }
        try #require(rows.count > 60)
        var folded = ListSection(id: "folded", header: model.header(model.groups[0]), rows: Array(rows[0..<20]), isCollapsed: true)
        var open = ListSection(id: "open", header: model.header(model.groups[1]), rows: Array(rows[20...]))
        let whole = Self.engine(ListSnapshot(sections: [folded, open]))
        let edited = Self.engine(ListSnapshot(sections: [folded, open]))
        var time = 1.0
        func step(_ name: String, _ edit: ListEdit, edits: Int) {
            whole.apply(ListSnapshot(sections: [folded, open]), animated: true)
            #expect(edited.apply(edit, animated: true), "\(name): the edit did not fit")
            #expect(edited.counters.editsApplied == edits, "\(name): edits applied")
            Self.expectSame(whole, edited, name)
            for dt in [0.016, 0.1, 0.6] {
                #expect(Self.drawn(whole.frame(at: time + dt)) == Self.drawn(edited.frame(at: time + dt)), "\(name) at +\(dt)")
            }
            time += 0.6
        }
        let fresh = EditListModel.row(model.fresh())
        open.rows.insert(fresh, at: 5)
        step("insert", ListEdit(inserted: [ListEdit.Insert(section: 1, index: 5, row: fresh)]), edits: 1)
        let gone = open.rows.remove(at: 10)
        step("remove", ListEdit(removed: [gone.id]), edits: 2)
        let hidden = folded.rows.remove(at: 3)
        step("inside the collapsed section", ListEdit(removed: [hidden.id]), edits: 2)
    }

    /// At 5000 rows, a fold of a group of 10 and a row coming or going touch those rows alone: the whole snapshot's
    /// apply wrote and indexed all 5000.
    @Test func aFoldOfTenAndASpliceAtN5000TouchOnlyTheirRows() {
        var model = EditListModel(ListFixture.make(count: 5_000, seed: 1))
        // A group of exactly 10 near the top, open.
        model.groups[0].members = Array(model.groups[0].members.prefix(10))
        model.groups[0].collapsed = false
        let whole = Self.engine(model.snapshot)
        let edited = Self.engine(model.snapshot)
        #expect(edited.items.count > 4_000)
        func cost(_ engine: ListLayoutEngine, _ body: () -> Void) -> (applied: Int, indexed: Int, estimated: Int) {
            let before = engine.counters
            body()
            let after = engine.counters
            return (after.rowsApplied - before.rowsApplied, after.rowsIndexed - before.rowsIndexed,
                    after.heightsEstimated - before.heightsEstimated)
        }
        for step in 0..<2 {
            let edit = model.fold(0)
            let collapsing = model.groups[0].collapsed
            let a = cost(whole) { whole.apply(model.snapshot, animated: true) }
            let b = cost(edited) { #expect(edited.apply(edit, animated: true)) }
            print("ListEditApplyTests n5000 fold \(step) (collapsing \(collapsing)): whole \(a), edit \(b)")
            #expect(a.applied == whole.items.count && a.indexed == whole.items.count, "whole fold: \(a)")
            #expect(b.applied == 11, "fold \(step) (collapsing \(collapsing)): rows applied \(b)")
            #expect(b.indexed == 10, "fold \(step): rows indexed \(b)")
            #expect(b.estimated <= (collapsing ? 0 : 10), "fold \(step): heights estimated \(b)")
            Self.expectSame(whole, edited, "fold \(step)")
            _ = whole.frame(at: 2 + Double(step)); _ = edited.frame(at: 2 + Double(step))
        }
        // A row comes among the loose rows, and goes.
        let row = model.fresh()
        model.loose.insert(row, at: 3)
        let insert = model.edit(removed: [], inserted: [row.id], changed: [])
        let a = cost(whole) { whole.apply(model.snapshot, animated: true) }
        let b = cost(edited) { #expect(edited.apply(insert, animated: true)) }
        #expect(a.applied == whole.items.count)
        #expect(b.applied == 1 && b.indexed == 1 && b.estimated <= 1, "insert: \(b)")
        model.loose.remove(at: 3)
        let remove = model.edit(removed: [row.id], inserted: [], changed: [])
        let c = cost(edited) { #expect(edited.apply(remove, animated: true)) }
        whole.apply(model.snapshot, animated: true)
        print("ListEditApplyTests n5000 insert: whole \(a), edit \(b); remove: edit \(c)")
        #expect(c.applied == 1 && c.indexed == 1 && c.estimated == 0, "remove: \(c)")
        Self.expectSame(whole, edited, "splice")
    }
}

@Suite struct ListIndexEditTests {
    /// The blocked height index agrees with a plain array through inserts, removals and height changes anywhere.
    @Test func heightIndexAgreesWithAnArrayThroughEdits() {
        var rng = SplitMix(seed: 9)
        var heights = (0..<700).map { _ in Double(rng.next() % 60) }
        var index = ListHeightIndex(heights: heights)
        for step in 0..<1_500 {
            switch rng.next() % 4 {
            case 0:
                let at = Int(rng.next() % UInt64(heights.count + 1))
                let new = (0..<Int(1 + rng.next() % 150)).map { _ in Double(rng.next() % 60) }
                heights.insert(contentsOf: new, at: at)
                index.insert(new, at: at)
            case 1 where heights.count > 10:
                let at = Int(rng.next() % UInt64(heights.count))
                let end = min(heights.count, at + Int(1 + rng.next() % 150))
                heights.removeSubrange(at..<end)
                index.remove(at..<end)
            default:
                guard !heights.isEmpty else { continue }
                let at = Int(rng.next() % UInt64(heights.count))
                heights[at] = Double(rng.next() % 90)
                index.set(at, heights[at])
            }
            #expect(index.count == heights.count)
            guard !heights.isEmpty else { continue }
            let probe = Int(rng.next() % UInt64(heights.count))
            #expect(index.height(probe) == heights[probe], "step \(step)")
            #expect(abs(index.top(probe) - heights[..<probe].reduce(0, +)) < 1e-6, "step \(step)")
            let total = heights.reduce(0, +)
            #expect(abs(index.total - total) < 1e-6, "step \(step)")
            let offset = Double(rng.next() % UInt64(max(1, total + 50)))
            let found = index.block(at: offset)
            var sum = 0.0, expected = heights.count - 1
            for (k, height) in heights.enumerated() {
                if sum + height > offset { expected = k; break }
                sum += height
            }
            #expect(found.index == expected || heights[found.index] == 0 || heights[expected] == 0, "step \(step): \(found.index) \(expected)")
        }
    }

    /// The index by id agrees with a plain array through inserts and removals anywhere, many at one place too (its
    /// labels run out of room there and are made again).
    @Test func idIndexAgreesWithAnArrayThroughEdits() {
        var rng = SplitMix(seed: 13)
        func item(_ id: String) -> ListItem {
            ListItem(row: ListRow(id: id, content: id), sectionIndex: 0, sectionID: "s", isHeader: false)
        }
        var items = (0..<500).map { item("r\($0)") }
        var index = ListIDIndex(items)
        var serial = 0
        for step in 0..<2_000 {
            if rng.next() % 3 != 0 || items.count < 10 {
                // Often at the same place (row 1, or row 0 once a removal emptied the list), as new rows under a title.
                let at = rng.next() % 4 == 0 ? min(1, items.count) : Int(rng.next() % UInt64(items.count + 1))
                let new = (0..<Int(1 + rng.next() % 3)).map { _ -> ListItem in serial += 1; return item("n\(serial)") }
                items.insert(contentsOf: new, at: at)
                index.insert(new.map(\.row.id), at: at, order: items)
            } else {
                let at = Int(rng.next() % UInt64(items.count))
                let end = min(items.count, at + Int(1 + rng.next() % 20))
                let ids = items[at..<end].map(\.row.id)
                items.removeSubrange(at..<end)
                index.remove(at..<end, ids: ids)
            }
            #expect(index.count == items.count)
            for _ in 0..<8 where !items.isEmpty {
                let probe = Int(rng.next() % UInt64(items.count))
                #expect(index[items[probe].row.id] == probe, "step \(step)")
            }
        }
        for (offset, item) in items.enumerated() where index[item.row.id] != offset {
            Issue.record("\(item.row.id) at \(String(describing: index[item.row.id])), not \(offset)")
            break
        }
        #expect(index["r-none"] == nil)
    }
}
