import CoreGraphics
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What one sidebar row change sends to Rust and reads back, at 200, 2,000 and 15,000 rows.
///
/// A hang journal of a 1,484-workspace session put 13% of 20.3 s of main-thread stalls (23 stalls, the longest 184 ms)
/// in the layout splice: one loose row's insert or close sent every node and every row of its section as JSON
/// (`SidebarLayoutWire.Workspace.init`, `Row.encode`), decoded every row back, and looked every row's content up by a
/// hash of its whole workspace value (`RowContentCache`). The layout's rows now live in a Rust handle
/// (`SidebarLayoutHandle`) and a change crosses with its own rows.
///
/// Counts, not times, so they never flake: the rows and nodes a change writes, the rows it reads back, the seeds, and
/// every other call into Rust (`SidebarLayoutCrossing`, read from the task's own meter). Each change must also leave
/// exactly the rows `SidebarLayout.make` lays out for the new sections. Prints `LAYOUT-DELTA-COST` lines, with the
/// time of a seed and of each change for the record (not asserted).
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)))
struct SidebarLayoutDeltaCostTests {
    static let sizes = [200, 2_000, 15_000]
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let metrics = SidebarLayoutMetrics.standard

    static func workspace(_ name: String) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID("ld-\(name)"), title: "workspace \(name)")
    }

    /// `count` loose rows, with a group of three as node 20.
    static func nodes(_ count: Int) -> [SidebarNode] {
        var nodes = (0..<count).map { SidebarNode.workspace(workspace("\($0)")) }
        let group = SidebarGroup(id: GroupID("ld-g"), name: "Group", color: .green, workspaces: (0..<3).map { workspace("g\($0)") })
        nodes.insert(.group(group), at: 20)
        return nodes
    }

    static func section(_ nodes: [SidebarNode]) -> SidebarSection { SidebarSection(kind: .machine(machine), nodes: nodes) }

    static func made(_ nodes: [SidebarNode], _ o: SidebarLayoutOptions) -> SidebarLayout {
        SidebarLayout.make(sections: [section(nodes)], metrics: metrics, options: o)
    }

    /// The set that added node `k` of `nodes`.
    static func insertion(_ nodes: [SidebarNode], _ k: Int) -> SidebarRowInsertion {
        SidebarRowInsertion(from: 0, to: 1, content: 0, section: section(nodes), node: k)
    }

    /// Takes node `k` out of `nodes`; the set that did.
    static func removal(_ nodes: inout [SidebarNode], _ k: Int) -> SidebarRowRemoval? {
        guard case let .workspace(ws) = nodes[k] else { return nil }
        nodes.remove(at: k)
        return SidebarRowRemoval(from: 0, to: 1, content: 0, section: section(nodes), node: k, workspace: ws, insertion: nil)
    }

    /// Counts as one typed list, so a comparison with a literal reads one way.
    static func ints(_ values: Int...) -> [Int] { values }

    static func microseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1000
    }

    /// One list of `count` rows taken through every kind of change; what each crossed and how long it took.
    struct Run {
        var crossings: [(name: String, crossing: SidebarLayoutCrossing, microseconds: Double)] = []
        var rows = 0

        func crossing(_ name: String) -> SidebarLayoutCrossing? { crossings.first { $0.name == name }?.crossing }
        /// What each change after the first crossed. A fold's other calls are its members' contents, which it reads
        /// through the row content cache as before: a list past the cache's 4,096 rows makes them again, so they
        /// are left out of the comparison between sizes.
        var changes: [[Int]] {
            crossings.dropFirst().map { $0.name.hasSuffix("fold") ? Array($0.crossing.counts.dropLast()) : $0.crossing.counts }
        }
    }

    static func run(_ count: Int) throws -> Run {
        let o = SidebarLayoutOptions()
        var nodes = Self.nodes(count)
        var layout = made(nodes, o)
        var run = Run(rows: layout.rows.count)

        // One change: what it crossed, that it spliced, that it made no row's content through the cache (the cache's
        // key hashes a whole workspace) past `lookups`, and that the rows are the ones a full layout makes.
        func change(_ name: String, lookups: Int = 0, _ body: () -> Bool) {
            let cached = o.rowContents.makes
            var applied = false
            var crossing = SidebarLayoutCrossing()
            let time = microseconds { crossing = SidebarLayoutCrossing.measure { applied = body() } }
            run.crossings.append((name, crossing, time))
            #expect(applied, "rows \(count), \(name): the list was laid out in full")
            #expect(o.rowContents.makes - cached <= lookups, "rows \(count), \(name): a row's content went through the cache")
            #expect(layout == made(nodes, o), "rows \(count), \(name): not the rows a full layout makes")
        }

        // The first splice after a full layout hands the handle every row, once.
        nodes.insert(.workspace(workspace("first")), at: 3)
        change("first insert (seeds)") { layout.insertLoose(insertion(nodes, 3), metrics: metrics, options: o) }

        nodes.insert(.workspace(workspace("new")), at: count / 2)
        change("insert") { layout.insertLoose(insertion(nodes, count / 2), metrics: metrics, options: o) }

        let closed = try #require(removal(&nodes, 7))
        change("remove") { layout.removeLoose(closed, metrics: metrics, options: o) }

        // A move: the row out, then back in at its new place (`SidebarListView.spliceRemoval`).
        let moved = try #require(removal(&nodes, 10))
        nodes.insert(.workspace(moved.workspace), at: nodes.count - 2)
        let back = insertion(nodes, nodes.count - 3)
        change("move") { layout.removeLoose(moved, metrics: metrics, options: o) && layout.insertLoose(back, metrics: metrics, options: o) }

        // A row whose new content is taller (`SidebarListView.spliceHeights`): its status block.
        var taller = workspace("5")
        taller.reported = SidebarWorkspaceStatus(entries: [.init(key: "build", text: "Building")], progressLabel: "412 of 900 targets")
        let at = try #require(layout.position(of: .workspace(taller.id)))
        let node = try #require(nodes.firstIndex { if case let .workspace(ws) = $0 { ws.id == taller.id } else { false } })
        nodes[node] = .workspace(taller)
        let content = o.rowContent(taller, machine: nil)
        let height = metrics.resolved(for: o).height(for: content)
        #expect(height > layout.rows[at].height, "rows \(count): the status did not make the row taller")
        change("height") {
            layout.resizeRow(at: at, to: height, content: content)
            return true
        }

        // A group's fold and unfold: the handle follows, nothing is seeded again. Its three members' contents are
        // read through the cache, as before this change.
        let grouped = try #require(nodes.firstIndex { if case .group = $0 { true } else { false } })
        for collapsed in [true, false] {
            guard case var .group(group) = nodes[grouped] else { continue }
            group.isCollapsed = collapsed
            nodes[grouped] = .group(group)
            change(collapsed ? "fold" : "unfold", lookups: group.workspaces.count) {
                layout.fold(group, collapsed: collapsed, in: section(nodes), metrics: metrics, options: o)
            }
        }

        // And after all of it a change still crosses alone.
        nodes.insert(.workspace(workspace("last")), at: 1)
        change("insert after") { layout.insertLoose(insertion(nodes, 1), metrics: metrics, options: o) }

        // The list splices a copy of the layout it shows (`var layout = displayed`): the copy shares the handle and
        // carries the token on, so the splice seeds nothing.
        nodes.insert(.workspace(workspace("copied")), at: 2)
        let shown = layout
        change("insert into a copy") { layout.insertLoose(insertion(nodes, 2), metrics: metrics, options: o) }
        #expect(shown.rows.count + 1 == layout.rows.count, "rows \(count): the shown layout changed with its copy")
        return run
    }

    @Test func oneChangeCrossesWithItsOwnRowsAt200Or15000() throws {
        var runs: [Int: Run] = [:]
        for count in Self.sizes {
            let run = try Self.run(count)
            runs[count] = run
            for entry in run.crossings {
                print(String(format: "LAYOUT-DELTA-COST rows=%d %@: %@ time=%.0fus", run.rows, entry.name, entry.crossing.description, entry.microseconds))
            }
            // The seed: every row once, as bytes.
            let first = try #require(run.crossing("first insert (seeds)"))
            #expect(first.seeds == 1 && first.seedRows == run.rows, "rows \(count): \(first)")
            #expect(first.configures == 1, "rows \(count): \(first)")
            // No change after it seeds or configures again: not an insert, a close, a move, a height, a fold.
            for entry in run.crossings.dropFirst() {
                #expect(entry.crossing.seeds == 0 && entry.crossing.configures == 0, "rows \(count), \(entry.name) seeded again: \(entry.crossing)")
            }
            // An insert: its row and the two nodes beside it out, its row back.
            let insert = try #require(run.crossing("insert"))
            #expect(Self.ints(insert.applies, insert.rowsSent, insert.rowsRead) == [1, 3, 1], "rows \(count): \(insert)")
            // A close: its row out, none back.
            let remove = try #require(run.crossing("remove"))
            #expect(Self.ints(remove.applies, remove.rowsSent, remove.rowsRead, remove.otherCalls) == [1, 1, 0, 0], "rows \(count): \(remove)")
            // A move: a close and an insert.
            let move = try #require(run.crossing("move"))
            #expect(Self.ints(move.applies, move.rowsSent, move.rowsRead) == [2, 4, 1], "rows \(count): \(move)")
            // A height: two numbers, no row.
            let height = try #require(run.crossing("height"))
            #expect(Self.ints(height.resizes, height.applies, height.rowsSent, height.rowsRead, height.otherCalls) == [1, 0, 0, 0, 0], "rows \(count): \(height)")
            // A fold: the group and its three members out, no row back; an unfold reads the three back.
            let fold = try #require(run.crossing("fold")), unfold = try #require(run.crossing("unfold"))
            #expect(Self.ints(fold.applies, fold.rowsSent, fold.rowsRead) == [1, 4, 0], "rows \(count): \(fold)")
            #expect(Self.ints(unfold.applies, unfold.rowsSent, unfold.rowsRead) == [1, 4, 3], "rows \(count): \(unfold)")
        }
        // Nothing a change crosses with grows with the list (the reply's bytes hold two integers per later row of
        // the section, read in place: printed above, not a row and not counted here).
        let small = try #require(runs[200]), large = try #require(runs[15_000])
        #expect(small.changes == large.changes, "what a change crosses grows with the list: \(small.changes) at 200, \(large.changes) at 15,000")
        #expect(small.changes == runs[2_000]?.changes)
    }

    /// A seed's cost per row, for the record: the bytes of every row written and read once. Median of five.
    @Test func aSeedCostsEveryRowOnce() {
        for count in Self.sizes {
            let layout = Self.made(Self.nodes(count), SidebarLayoutOptions())
            var times: [Double] = []
            var bytes = 0
            for _ in 0..<5 {
                let handle = SidebarLayoutHandle()
                var token: UInt64 = 0
                var crossing = SidebarLayoutCrossing()
                times.append(Self.microseconds { crossing = SidebarLayoutCrossing.measure { token = handle.seed(layout) } })
                bytes = crossing.seedBytes
                #expect(token != 0, "rows \(count): the seed was refused")
                #expect(crossing.seedRows == layout.rows.count && crossing.seeds == 1)
            }
            let median = times.sorted()[times.count / 2]
            print(String(format: "LAYOUT-DELTA-COST seed rows=%d bytes=%d (%.0f a row) median=%.0fus (%.0fns a row)",
                         layout.rows.count, bytes, Double(bytes) / Double(layout.rows.count), median, median * 1000 / Double(layout.rows.count)))
        }
    }

    /// One splice of `layout`: whether it applied, and what crossed.
    static func spliced(_ body: () -> Bool) -> (applied: Bool, crossing: SidebarLayoutCrossing) {
        var applied = false
        let crossing = SidebarLayoutCrossing.measure { applied = body() }
        return (applied, crossing)
    }

    @Test func aHandleThatHoldsOtherRowsSeedsAgainInsteadOfAnsweringWrong() throws {
        let o = SidebarLayoutOptions()
        let metrics = Self.metrics
        var nodesA = Self.nodes(200)
        var a = Self.made(nodesA, o)
        nodesA.insert(.workspace(Self.workspace("a0")), at: 3)
        var result = Self.spliced { a.insertLoose(Self.insertion(nodesA, 3), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 1, "\(result.crossing)")

        // A copy shares the handle. The first takes a change the copy does not.
        var b = a
        var nodesB = nodesA
        nodesA.insert(.workspace(Self.workspace("a1")), at: 50)
        result = Self.spliced { a.insertLoose(Self.insertion(nodesA, 50), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 0, "\(result.crossing)")
        #expect(a == Self.made(nodesA, o))

        // The copy's change is answered about the copy's rows: the handle takes them first (one seed).
        let closed = try #require(Self.removal(&nodesB, 9))
        result = Self.spliced { b.removeLoose(closed, metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 1, "the copy was answered from the other rows: \(result.crossing)")
        #expect(b == Self.made(nodesB, o))

        // Now the first is the one the handle does not hold.
        nodesA.insert(.workspace(Self.workspace("a2")), at: 0)
        result = Self.spliced { a.insertLoose(Self.insertion(nodesA, 0), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 1, "\(result.crossing)")
        #expect(a == Self.made(nodesA, o))

        // A change the handle is not told of (a drag's look writes rows itself): the next splice seeds.
        a.replaceRows(0..<0, with: [], shiftingFollowingBy: 0)
        nodesA.insert(.workspace(Self.workspace("a3")), at: 5)
        result = Self.spliced { a.insertLoose(Self.insertion(nodesA, 5), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 1, "\(result.crossing)")
        #expect(a == Self.made(nodesA, o))

        // A row's content in place, its frame kept (a title): the handle still holds these rows.
        var renamed = Self.workspace("a3")
        renamed.title = "renamed"
        nodesA[5] = .workspace(renamed)
        a.setContent(o.rowContent(renamed, machine: nil), for: .workspace(renamed.id))
        let gone = try #require(Self.removal(&nodesA, 30))
        result = Self.spliced { a.removeLoose(gone, metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 0, "a content patch seeded every row again: \(result.crossing)")
        #expect(a == Self.made(nodesA, o))

        // A full layout is a new value with no handle: its first splice seeds.
        var fresh = Self.made(nodesA, o)
        nodesA.insert(.workspace(Self.workspace("a4")), at: 8)
        result = Self.spliced { fresh.insertLoose(Self.insertion(nodesA, 8), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.seeds == 1, "\(result.crossing)")
        #expect(fresh == Self.made(nodesA, o))
    }

    @Test func otherOptionsAreSentAgainAndTheSelectionRidesOnTheChange() throws {
        let o = SidebarLayoutOptions()
        let metrics = Self.metrics
        var nodes = Self.nodes(200)
        var layout = Self.made(nodes, o)
        nodes.insert(.workspace(Self.workspace("o0")), at: 3)
        var result = Self.spliced { layout.insertLoose(Self.insertion(nodes, 3), metrics: metrics, options: o) }
        #expect(result.applied && result.crossing.configures == 1, "\(result.crossing)")

        // The selection moves with a create: no options cross again.
        var selecting = o
        selecting.activeWorkspaceID = WorkspaceID("ld-o1")
        nodes.insert(.workspace(Self.workspace("o1")), at: 9)
        result = Self.spliced { layout.insertLoose(Self.insertion(nodes, 9), metrics: metrics, options: selecting) }
        #expect(result.applied && result.crossing.configures == 0 && result.crossing.seeds == 0, "\(result.crossing)")
        #expect(layout == Self.made(nodes, selecting))

        // Other options lay the same rows out here (no row is Done): they cross once, the rows do not.
        var folding = o
        folding.foldsDone = true
        nodes.insert(.workspace(Self.workspace("o2")), at: 12)
        result = Self.spliced { layout.insertLoose(Self.insertion(nodes, 12), metrics: metrics, options: folding) }
        #expect(result.applied && result.crossing.configures == 1 && result.crossing.seeds == 0, "\(result.crossing)")
        #expect(layout == Self.made(nodes, folding))

        // A row the rule refuses (it folds behind Done) leaves the layout and the handle as they were.
        var done = Self.workspace("o3")
        done.taskStatus = .done
        var refused = nodes
        refused.insert(.workspace(done), at: 4)
        let before = layout
        result = Self.spliced { layout.insertLoose(Self.insertion(refused, 4), metrics: metrics, options: folding) }
        #expect(!result.applied && layout == before && result.crossing.seeds == 0, "\(result.crossing)")
        nodes.insert(.workspace(Self.workspace("o4")), at: 4)
        result = Self.spliced { layout.insertLoose(Self.insertion(nodes, 4), metrics: metrics, options: folding) }
        #expect(result.applied && result.crossing.seeds == 0, "a refusal made the next splice seed: \(result.crossing)")
        #expect(layout == Self.made(nodes, folding))
    }

    /// Under the session tree (lineage nesting, on by default) a root no session started and that started none is
    /// spliced in and out; a sub-session, or the tree's keycaps, lay the list out in full. The sub-sessions here are
    /// the last nodes and draw under their parents, so rows above a splice are later nodes' and are renumbered too.
    @Test func aLoneRootIsSplicedUnderTheSessionTree() throws {
        let metrics = Self.metrics
        for count in [200, 15_000] {
            var o = SidebarLayoutOptions()
            var nodes = (0..<count).map { SidebarNode.workspace(Self.workspace("\($0)")) }
            var parents: [WorkspaceID: WorkspaceID] = [:]
            for parent in stride(from: 3, to: count, by: 10) {
                let child = Self.workspace("\(parent)-s")
                parents[child.id] = WorkspaceID("ld-\(parent)")
                nodes.append(.workspace(child))
            }
            o.sessionTree = SidebarSessionTreeState(parents: parents)
            var layout = Self.made(nodes, o)

            nodes.insert(.workspace(Self.workspace("root")), at: count / 2)
            var result = Self.spliced { layout.insertLoose(Self.insertion(nodes, count / 2), metrics: metrics, options: o) }
            #expect(result.applied && result.crossing.seeds == 1, "rows \(count): \(result.crossing)")
            #expect(Self.ints(result.crossing.applies, result.crossing.rowsSent, result.crossing.rowsRead) == [1, 3, 1], "rows \(count): \(result.crossing)")
            #expect(layout == Self.made(nodes, o), "rows \(count): the spliced root is not where a full layout puts it")

            let closed = try #require(Self.removal(&nodes, 0))
            result = Self.spliced { layout.removeLoose(closed, metrics: metrics, options: o) }
            #expect(result.applied && result.crossing.seeds == 0, "rows \(count): \(result.crossing)")
            #expect(layout == Self.made(nodes, o), "rows \(count): a root's close is not what a full layout draws")

            // A sub-session's close changes its parent's row: refused, and nothing changed.
            var without = nodes
            let sub = try #require(Self.removal(&without, without.count - 1))
            let before = layout
            result = Self.spliced { layout.removeLoose(sub, metrics: metrics, options: o) }
            #expect(!result.applied && layout == before, "rows \(count): a sub-session's close was spliced")

            // The tree's keycaps number the rows: a new row renumbers them, so the list lays out.
            var keyed = o
            keyed.keycaps = [WorkspaceID("ld-0"): 1]
            var numbered = Self.made(nodes, keyed)
            var more = nodes
            more.insert(.workspace(Self.workspace("keyed")), at: 4)
            result = Self.spliced { numbered.insertLoose(Self.insertion(more, 4), metrics: metrics, options: keyed) }
            #expect(!result.applied, "rows \(count): a row was spliced under keycaps")

            // A row whose chevron changes in place is no longer where the handle's rows say: the next splice seeds.
            let key = SidebarRowKey.workspace(WorkspaceID("ld-1"))
            var content = try #require(layout.row(for: key)?.content)
            content.treeFold = .collapsed
            layout.setContent(content, for: key)
            let gone = try #require(Self.removal(&nodes, 5))
            result = Self.spliced { layout.removeLoose(gone, metrics: metrics, options: o) }
            #expect(result.crossing.seeds == 1, "rows \(count): a changed chevron did not seed: \(result.crossing)")
        }
    }

    /// A batch (`SidebarListView.spliceEdits`): three rows added next to each other, spliced first node first. Each
    /// sends the nodes up to the first one the batch does not add, never the section.
    @Test func aBatchSendsOnlyTheNodesBesideItsRows() {
        let o = SidebarLayoutOptions()
        var counts: [Int: [Int]] = [:]
        for count in Self.sizes {
            var nodes = Self.nodes(count)
            var layout = Self.made(nodes, o)
            let added = [40, 41, 42]
            for (offset, k) in added.enumerated() { nodes.insert(.workspace(Self.workspace("b\(offset)")), at: k) }
            var pending = Set(added)
            var applied = 0
            let crossing = SidebarLayoutCrossing.measure {
                for k in added {
                    pending.remove(k)
                    if layout.insertLoose(Self.insertion(nodes, k), metrics: Self.metrics, options: o, pending: pending) { applied += 1 }
                }
            }
            #expect(applied == 3, "rows \(count): a row of the batch was not spliced")
            #expect(layout == Self.made(nodes, o), "rows \(count): not the rows a full layout makes")
            // 3 rows, and beside them 4 + 3 + 2 nodes (the node before, the batch's later nodes, the first node after).
            #expect(Self.ints(crossing.seeds, crossing.applies, crossing.rowsSent, crossing.rowsRead) == [1, 3, 12, 3], "rows \(count): \(crossing)")
            counts[count] = [crossing.seeds, crossing.configures, crossing.applies, crossing.resizes, crossing.rowsSent, crossing.rowsRead, crossing.otherCalls]
            print("LAYOUT-DELTA-COST rows=\(layout.rows.count) batch of 3: \(crossing)")
        }
        #expect(counts[200] == counts[15_000], "what a batch crosses grows with the list: \(counts)")
    }
}
