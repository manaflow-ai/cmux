@testable import CmuxNextSidebar
import Foundation
import Testing

/// A structural change of the sidebar's sections, counted (`ChangedWindow`, `RustSidebarSections.Pair`): a set hands
/// the model every row again, and finding the change hashed and compared every row by its whole value (40 stalls of
/// up to 406 ms in a 1,484-workspace session). One insert, remove or move now compares, hashes and encodes the rows of
/// its window (one row, or the rows between a move's two places), at 200 rows as at 15,000, and a set that changed
/// nothing or only a row's content encodes none; every loose-row rule answers what it answered for the whole lists.
@Suite struct SidebarStructuralChangeCountTests {
    private nonisolated final class Counts: @unchecked Sendable {
        var hashes = 0, compares = 0
    }

    /// A row stand-in whose whole-value hash and `==` are counted. `storage` stands for a row's shared storage: copies
    /// of one probe hold one, and a probe that is written takes a new one (as `SidebarWorkspace` does).
    private nonisolated struct Probe: Identifiable, Hashable {
        let id: Int
        var text: String { didSet { storage = Counts() } }
        let counts: Counts
        var storage = Counts()

        static func == (lhs: Probe, rhs: Probe) -> Bool {
            lhs.counts.compares += 1
            return lhs.id == rhs.id && lhs.text == rhs.text
        }

        func hash(into hasher: inout Hasher) {
            counts.hashes += 1
            hasher.combine(id)
        }
    }

    nonisolated static let sizes = [200, 2_000, 15_000]

    /// One insert, one remove and one move: no row is hashed, the only rows compared by value are the two at the
    /// window's ends (where the scan stops), and the window is the changed rows.
    @Test(arguments: sizes)
    func oneStructuralChangeReadsItsWindow(rows: Int) {
        let counts = Counts()
        let old = (0..<rows).map { Probe(id: $0, text: "row number \($0) with a long title", counts: counts) }
        let at = rows / 2
        var inserted = old
        inserted.insert(Probe(id: rows, text: "new", counts: counts), at: at)
        var removed = old
        removed.remove(at: at)
        var moved = old
        moved.insert(moved.remove(at: at), at: at + 5)

        func window(_ name: String, _ new: [Probe], expecting range: (old: Range<Int>, new: Range<Int>)) {
            (counts.hashes, counts.compares) = (0, 0)
            var work = ChangedWindow.Work()
            let found = ChangedWindow.of(old, new, copy: { $0.storage === $1.storage }, work: &work)
            print("structural-window rows=\(rows) change=\(name) value_compares=\(counts.compares) value_hashes=\(counts.hashes) "
                + "window_old=\(found.range(in: old.count).count) window_new=\(found.range(in: new.count).count) copies=\(work.copies)")
            #expect(found.range(in: old.count) == range.old, "\(name): the old window")
            #expect(found.range(in: new.count) == range.new, "\(name): the new window")
            #expect(counts.hashes == 0, "\(name): \(counts.hashes) rows hashed by value")
            #expect(counts.compares <= 2, "\(name): \(counts.compares) rows compared by value at \(rows) rows")
            #expect(work.compared == counts.compares)
        }
        window("insert", inserted, expecting: (at..<at, at..<(at + 1)))
        window("remove", removed, expecting: (at..<(at + 1), at..<at))
        window("move", moved, expecting: (at..<(at + 6), at..<(at + 6)))
        // A content-only change is its one row; an unchanged list is no window and reads no row by value.
        var retitled = old
        retitled[at].text = "renamed"
        window("content", retitled, expecting: (at..<(at + 1), at..<(at + 1)))
        window("none", Array(old), expecting: (rows..<rows, rows..<rows))
        (counts.hashes, counts.compares) = (0, 0)
        var work = ChangedWindow.Work()
        var copy = old
        copy.append(old[0])
        copy.removeLast() // another storage, the same rows
        let same = ChangedWindow.of(old, copy, copy: { $0.storage === $1.storage }, work: &work)
        #expect(same.isEmpty(old: rows, new: rows) && counts.compares == 0 && work.copies == rows)
    }

    /// A row is its fields in shared storage: a copy is the same storage, a write gives the written copy its own and
    /// leaves the other as it was, and rows made apart with equal fields are equal and hash alike.
    @Test func aRowIsCopiedOnWrite() {
        let row = SidebarWorkspace(id: WorkspaceID("ws-1"), title: "one", directory: "/tmp/1")
        var copy = row
        #expect(copy.isSameCopy(as: row) && copy == row)
        copy.title = "two"
        copy.tabs.append(SidebarTab(id: TabID("t"), title: "tab", kind: .terminal))
        #expect(!copy.isSameCopy(as: row) && copy != row)
        #expect(row.title == "one" && row.tabs.isEmpty && copy.title == "two" && copy.tabs.count == 1)
        let again = SidebarWorkspace(id: WorkspaceID("ws-1"), title: "one", directory: "/tmp/1")
        #expect(!again.isSameCopy(as: row) && again == row && again.hashValue == row.hashValue)
        #expect(Set([row, again, copy]).count == 2)
        var held = [row, row]
        held[0].muted = true
        #expect(!held[0].isSameCopy(as: held[1]) && !held[1].muted && held[1].isSameCopy(as: row))
    }

    /// Rows that are equal but not copies (made again from their stores) are still found equal, by value.
    @Test func rowsMadeAgainAreComparedByValue() {
        let counts = Counts()
        func rows() -> [Probe] { (0..<50).map { Probe(id: $0, text: String(repeating: "x", count: 40) + "\($0)", counts: counts) } }
        var work = ChangedWindow.Work()
        let (old, new) = (rows(), rows())
        let found = ChangedWindow.of(old, new, copy: { $0.storage === $1.storage }, work: &work)
        #expect(found.isEmpty(old: 50, new: 50))
        #expect(work.compared == 50 && counts.compares == 50)
        #expect(ChangedWindow.same(old, 10..<20, new, 10..<20, copy: { $0.storage === $1.storage }, work: &work))
        #expect(!ChangedWindow.same(old, 10..<20, new, 11..<21, copy: { $0.storage === $1.storage }, work: &work))
        #expect(!ChangedWindow.same(old, 45..<55, new, 45..<55, copy: { $0.storage === $1.storage }, work: &work), "a range past the end is no match")
    }

    private nonisolated static func row(_ index: Int, title: String? = nil) -> SidebarNode {
        .workspace(SidebarWorkspace(id: WorkspaceID("ws-\(index)"), title: title ?? "workspace number \(index) of the list", directory: "/tmp/\(index)"))
    }

    private nonisolated static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    private nonisolated static func sections(_ nodes: [SidebarNode], pinned: [SidebarNode] = []) -> [SidebarSection] {
        [SidebarSection(kind: .pinned, nodes: pinned), SidebarSection(kind: .machine(machine), nodes: nodes)]
    }

    /// The sets a list sees, over real rows: what each loose-row rule answers for the changed windows is what it
    /// answered for the whole lists (the request made with a dictionary of every row), and the request carries the
    /// window's rows only.
    @Test(arguments: sizes)
    func theRulesAnswerAsForTheWholeLists(rows: Int) throws {
        let nodes = (0..<rows).map { Self.row($0) }
        let old = Self.sections(nodes, pinned: [Self.row(rows + 10)])
        let at = rows / 2
        func changed(_ change: (inout [SidebarNode]) -> Void) -> [SidebarSection] {
            var next = nodes
            change(&next)
            return Self.sections(next, pinned: old[0].nodes)
        }
        let cases: [(name: String, new: [SidebarSection], encoded: Int)] = [
            ("insert", changed { $0.insert(Self.row(rows), at: at) }, 1),
            ("insert first", changed { $0.insert(Self.row(rows), at: 0) }, 1),
            ("insert last", changed { $0.append(Self.row(rows)) }, 1),
            ("remove", changed { $0.remove(at: at) }, 1),
            ("move down", changed { $0.insert($0.remove(at: at), at: at + 7) }, 16),
            ("move up", changed { $0.insert($0.remove(at: at), at: at - 7) }, 16),
            ("batch", changed { $0.remove(at: at + 3); $0.insert(Self.row(rows), at: at); $0.insert(Self.row(rows + 1), at: at + 2) }, 9),
            ("renamed", changed { $0[at] = Self.row(at, title: "renamed") }, 2),
            ("swapped", changed { $0.swapAt(at, at + 3) }, 8),
            ("to pinned", [SidebarSection(kind: .pinned, nodes: [nodes[at], old[0].nodes[0]]), changed { $0.remove(at: at) }[1]], 2),
            ("none", Self.sections(nodes, pinned: old[0].nodes), 0),
        ]
        for (name, new, encoded) in cases {
            let pair = RustSidebarSections.Pair(from: old, to: new)
            let changes = try #require(pair.changes)
            let request = RustSidebarSections(old: old, new: new, changes: changes)
            let sent = (request.old + request.new).reduce(0) { $0 + $1.nodes.count }
            print("structural-set rows=\(rows) change=\(name) nodes_encoded=\(sent) nodes_compared=\(pair.work.compared) nodes_known_copies=\(pair.work.copies)")
            #expect(sent == encoded, "\(name): \(sent) nodes encoded at \(rows) rows")
            #expect(pair.work.compared <= 4, "\(name): \(pair.work.compared) rows compared by value at \(rows) rows")
            #expect(pair.isSame == (old == new), "\(name): whether the set changed anything")

            let insertion = try SidebarSectionsSkeletonKeyTests.referenceAnswer("loose_insertion", old: old, new: new, as: RustSectionsPlace.self)
            #expect(SidebarSection.looseInsertion(pair).map { [$0.section, $0.node] } == insertion.map { [$0.section, $0.node] }, "\(name): loose_insertion")
            let removal = try SidebarSectionsSkeletonKeyTests.referenceAnswer("loose_removal", old: old, new: new, as: RustSectionsPlace.self)
            #expect(SidebarSection.looseRemoval(pair).map { [$0.section, $0.node] } == removal.map { [$0.section, $0.node] }, "\(name): loose_removal")
            let move = try SidebarSectionsSkeletonKeyTests.referenceAnswer("loose_move", old: old, new: new, as: RustSidebarSections.Move.self)
            let moved = SidebarSection.looseMove(pair)
            #expect(moved.map { [$0.removal.section, $0.removal.node, $0.insertion.section, $0.insertion.node] }
                == move.map { [$0.removal.section, $0.removal.node, $0.insertion.section, $0.insertion.node] }, "\(name): loose_move")
            let edits = try SidebarSectionsSkeletonKeyTests.referenceAnswer("loose_edits", old: old, new: new, as: RustSidebarSections.Edits.self)
            #expect(SidebarSection.looseEdits(pair).map { $0.map { [[$0.section], $0.removed, $0.inserted] } }
                == edits.map { $0.edits.map { [[$0.section], $0.removed, $0.inserted] } }, "\(name): loose_edits")
            // The content changes are the ones a compare of every row finds.
            let content = SidebarSection.rowContentChanges(pair)
            #expect(content?.map(\.new.id) == Self.contentChangesByValue(old, new)?.map(\.id), "\(name): row content changes")
        }
    }

    /// The row content changes as a compare of every row finds them (the rule before the windows).
    private nonisolated static func contentChangesByValue(_ old: [SidebarSection], _ new: [SidebarSection]) -> [SidebarWorkspace]? {
        guard old.count == new.count else { return nil }
        var changed: [SidebarWorkspace] = []
        for (before, after) in zip(old, new) where before != after {
            guard before.hasShell(of: after), before.nodes.count == after.nodes.count else { return nil }
            for (b, a) in zip(before.nodes, after.nodes) where b != a {
                guard case let .workspace(was) = b, case let .workspace(now) = a, was.id == now.id else { return nil }
                changed.append(now)
            }
        }
        return changed
    }

    /// The model's set: one new row, one closed row and one moved row are told to the list with the section it drew
    /// (`before`, the very storage, so the list reads no row), and a set that changes nothing moves no revision.
    @MainActor @Test(arguments: sizes)
    func theModelTellsTheListWhichRowChanged(rows: Int) throws {
        let nodes = (0..<rows).map { Self.row($0) }
        let model = SidebarModel(sections: Self.sections(nodes))
        let at = rows / 2
        let drawn = try #require(model.sections.first { $0.machine != nil })
        var next = nodes
        next.insert(Self.row(rows), at: at)
        var revision = model.sectionsRevision
        model.setSections(Self.sections(next))
        let insertion = try #require(model.rowInsertion)
        #expect(insertion.node == at && insertion.to == model.sectionsRevision && model.sectionsRevision == revision &+ 1)
        #expect(insertion.before?.isDrawn(as: drawn) == true, "the list would compare every row")
        #expect(insertion.section.adds(nodeAt: at, to: drawn))

        let shown = try #require(model.sections.first { $0.machine != nil })
        next.remove(at: at + 1)
        model.setSections(Self.sections(next))
        let removal = try #require(model.rowRemoval)
        #expect(removal.node == at + 1 && removal.insertion == nil && removal.before?.isDrawn(as: shown) == true)
        #expect(shown.adds(nodeAt: at + 1, to: removal.section))

        next.insert(next.remove(at: 3), at: at)
        model.setSections(Self.sections(next))
        let move = try #require(model.rowRemoval)
        #expect(move.node == 3 && move.insertion?.node == at)

        revision = model.sectionsRevision
        model.setSections(Self.sections(next))
        #expect(model.sectionsRevision == revision, "an equal set is no structural change")
    }

    /// What one structural set still reads of every row, timed (printed, never asserted: a test build is not
    /// optimized): the scan for the window, the model's whole set, and the per-set walks around it.
    @MainActor @Test(arguments: sizes)
    func whatASetStillReadsOfEveryRow(rows: Int) {
        let nodes = (0..<rows).map { Self.row($0) }
        var next = nodes
        next.insert(Self.row(rows), at: rows / 2)
        let (old, new) = (Self.sections(nodes), Self.sections(next))
        func time(_ body: () -> Void) -> Double {
            let clock = ContinuousClock()
            return (0..<5).map { _ in clock.measure(body) }.min().map { Double($0.components.attoseconds) / 1e12 + Double($0.components.seconds) * 1e6 } ?? 0
        }
        let scan = time { _ = RustSidebarSections.Pair(from: old, to: new).isSame }
        let index = time { _ = SidebarRowIndex(new) }
        let paths = time { _ = SidebarModel.groupPaths(in: new) }
        let depths = time { _ = new.map { $0.resolvingGroupDepths() } }
        let byValue = time { _ = old == new }
        let model = SidebarModel(sections: old)
        var flip = false
        let set = time { flip.toggle(); model.setSections(flip ? new : old) }
        print("structural-remainder rows=\(rows) build=debug microseconds: window_scan=\(Int(scan)) row_index_build=\(Int(index)) "
            + "group_paths=\(Int(paths)) group_depths=\(Int(depths)) set_sections_total=\(Int(set)) whole_list_equal=\(Int(byValue))")
    }
}
