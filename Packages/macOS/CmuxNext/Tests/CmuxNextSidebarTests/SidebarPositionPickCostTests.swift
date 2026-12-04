@testable import CmuxNextSidebar
import Foundation
import Testing

/// What a position-based pick costs (`SidebarModel.allWorkspaces`, `selectableWorkspaces`, `orderedSelection`), and
/// that each returns what the walk of every row returned.
/// Leo 2026-11-27: "maybe we ought to optimize our ds & a for our tooling + whatever stuff wrt the rendering of the app
/// and whatnot". Cmd+1…9, next/previous sidebar tab, select first/last and a close's successor read these lists; each
/// read flattened every section and copied every row, and `orderedSelection` walked every row for a few selected ones.
/// Now the two lists are made once per write of the rows (`contentRevision`) and the selection sorts by its places in
/// `workspaceOrder`; a read at 11,000 rows must cost at most 4 times one at 1,100.
@MainActor @Suite(.serialized) struct SidebarPositionPickCostTests {
    static let sizes = [1100, 11000]
    static let reads = 500

    static func microseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1000
    }

    /// Per read (us): `read` on a model of `count` rows with 5 selected, once warm.
    static func cost(_ count: Int, _ read: (SidebarModel) -> Int) -> [Double] {
        let model = SidebarModel(sections: SidebarWorkspaceLookupCostTests.sections(count))
        var rng = LookupRNG(11)
        model.selection = Set((0..<5).map { _ in WorkspaceID("wl-\(rng.next() % UInt64(count))") })
        _ = read(model)
        var sink = 0
        let values = (0..<reads).map { _ in microseconds { sink &+= read(model) } }
        #expect(sink > 0)
        return values
    }

    static let picks: [(String, (SidebarModel) -> Int)] = [
        ("selectable", { $0.selectableWorkspaces.count }),
        ("all", { $0.allWorkspaces.count }),
        ("orderedSelection", { $0.orderedSelection.count }),
    ]

    @Test func pickCostIsFlatAsRowsGrow() {
        for (name, read) in Self.picks {
            var p50: [Int: Double] = [:]
            for count in Self.sizes {
                let values = Self.cost(count, read)
                p50[count] = SidebarWorkspaceLookupCostTests.stat(values, 0.5)
                print(String(format: "POSITION-PICK-COST %@ rows=%d p50=%.2fus p95=%.2fus", name, count,
                             p50[count] ?? 0, SidebarWorkspaceLookupCostTests.stat(values, 0.95)))
            }
            let small = p50[1100] ?? 0, large = p50[11000] ?? .infinity
            #expect(large <= max(small, 1) * 4, "\(name) at 11,000 rows costs \(large)us, at 1,100 rows \(small)us")
        }
    }

    /// The old walks are the oracle: after random row patches (a row turns placeholder or back), structural sets (a
    /// node dropped, a node added, two nodes swapped) and folds, each list equals the flatten of the rows, and the
    /// listed selection equals the tree order of the selection (a workspace listed twice counts at its first place).
    @Test func picksMatchTheWalk() {
        for seed in 1...40 as ClosedRange<UInt64> {
            var rng = LookupRNG(seed &* 17)
            var sections = SidebarWorkspaceLookupCostTests.sections(Int(rng.next() % 60) + 1, seed: seed)
            if let first = sections[0].nodes.first, case let .workspace(ws) = first { // listed twice
                sections[1].nodes.append(.workspace(SidebarWorkspace(id: ws.id, title: "twin")))
            }
            let model = SidebarModel(sections: sections)
            var added = 0
            for step in 0..<30 {
                let rows = model.sections.flatMap(\.workspaces)
                let pool = rows.count + 3
                model.selection = Set((0..<Int(rng.next() % 6)).map { _ in WorkspaceID("wl-\(rng.next() % UInt64(pool))") })
                #expect(model.allWorkspaces == rows, "seed \(seed) step \(step) all")
                #expect(model.selectableWorkspaces == rows.filter { !$0.rowState.isPending }, "seed \(seed) step \(step) selectable")
                // The old path: the walk's tree order of the selection (first listing of a twin), then Rust's rule
                // for the selected ones no row lists.
                var seen = Set<WorkspaceID>()
                let walk = SidebarEdits.treeOrder(model.selection, in: model.sections).filter { seen.insert($0).inserted }
                let old = walk.count < model.selection.count
                    ? RustSidebarModel.orderedSelection(model.selection, listed: walk, drawn: model.drawnSelectionOrder()) ?? walk
                    : walk
                #expect(model.orderedSelection == old, "seed \(seed) step \(step) selection \(model.orderedSelection) walk \(old)")
                var next = model.sections
                let s = Int(rng.next() % UInt64(next.count))
                switch rng.next() % 5 {
                case 0: // a row patch: same places, new content
                    if let row = rows.randomElement(using: &rng) {
                        var patched = row
                        patched.title += "*"
                        _ = model.patchWorkspaces([patched])
                    }
                case 1: // drop a node
                    if !next[s].nodes.isEmpty { next[s].nodes.remove(at: Int(rng.next() % UInt64(next[s].nodes.count))) }
                    model.sections = next
                case 2: // add a row, sometimes a placeholder
                    var ws = SidebarWorkspace(id: WorkspaceID("wl-new-\(seed)-\(added)"), title: "new")
                    if rng.next() % 2 == 0 { ws.rowState = .placeholder }
                    added += 1
                    next[s].nodes.insert(.workspace(ws), at: Int(rng.next() % UInt64(next[s].nodes.count + 1)))
                    model.sections = next
                case 3: // a reorder: swap two nodes
                    if next[s].nodes.count > 1 {
                        let a = Int(rng.next() % UInt64(next[s].nodes.count)), b = Int(rng.next() % UInt64(next[s].nodes.count))
                        next[s].nodes.swapAt(a, b)
                        model.sections = next
                    }
                default: // a fold
                    if let group = next[s].nodes.compactMap({ if case let .group(g) = $0 { g } else { nil } }).first {
                        model.setGroupCollapsed(group.id, !group.isCollapsed)
                    }
                }
            }
        }
    }
}

extension LookupRNG: RandomNumberGenerator {}
