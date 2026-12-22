@testable import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The whole list's model hands back the last build's rows that nothing changed (`WorkspacesListRowReuse`). A Mac's
/// tree with one workspace more or less modelled all 5000 rows again (8 to 9 ms of the main thread per change in the
/// list bench's insert-remove at n5000, where the paged UIKit list modelled a page). Reuse must never hand back a row
/// a whole build would model differently.
@MainActor
@Suite struct WorkspacesListRowReuseTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let macs = [
        MacDevice(id: "m1", name: "Mac Studio", isOnline: true),
        MacDevice(id: "m2", name: "MacBook Pro", isOnline: true),
        MacDevice(id: "m3", name: "Mac mini", isOnline: false),
    ]
    static let groups = [
        MacWorkspaceGroup(id: "g1", name: "Ship", color: "green", index: 0),
        MacWorkspaceGroup(id: "g2", name: "Fix", color: "red", index: 1),
    ]
    static let rights = WorkspaceCreator.MacRights(manage: true, arrange: true, group: true)

    /// A deterministic generator (a test that fails names its seed).
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static func row(_ index: Int, mac: String, place: Int) -> Workspace {
        var ws = Workspace(id: "w\(index)", macID: mac, title: "agent \(index)", directory: "~/src/p\(index % 7)", tabs: [],
                           lastActivityAt: now.addingTimeInterval(-Double(index * 13 % 997)),
                           isWorking: index % 5 == 0, focusOrder: index % 3)
        ws.sidebarIndex = place
        if index % 11 == 0 { ws.group = groups[index % 2] }
        return ws
    }

    static func rows(_ count: Int) -> [Workspace] {
        (0..<count).map { row($0, mac: macs[$0 % 3].id, place: $0 * 1000) }
    }

    static func basis(_ inbox: WorkspaceInbox) -> WorkspacesListRowReuse.Basis {
        WorkspacesListRowReuse.Basis(names: Dictionary(uniqueKeysWithValues: macs.map { ($0.id, $0.name) }),
                                     rights: Dictionary(uniqueKeysWithValues: macs.map { ($0.id, rights) }),
                                     pending: [], tracks: false, compact: false, showsMacNames: inbox.showsMacNames,
                                     stale: inbox.stale)
    }

    static func canArchive(_ ws: Workspace) -> Bool { !ws.title.hasSuffix("x") }

    static func make(_ ws: Workspace, _ inbox: WorkspaceInbox, selected: String?) -> WorkspaceRowModel {
        WorkspaceRowModel.make(ws, inbox: inbox, names: basis(inbox).names, rights: rights, pending: [], tracks: false,
                               compact: false, selected: selected, canArchive: canArchive)
    }

    /// Every row of `rows`' inbox, through `reuse`, and as a whole build makes them.
    static func build(_ reuse: WorkspacesListRowReuse, _ rows: [Workspace], selected: String?, version: Int)
        -> (got: [(String, WorkspacesListItem)], want: [(String, WorkspacesListItem)]) {
        let inbox = WorkspaceInbox(scope: .all, macs: macs, workspaces: rows)
        reuse.begin(basis(inbox), inbox: inbox)
        let listed = inbox.needsYou + inbox.pinned + inbox.recent + inbox.folds.flatMap(\.workspaces)
        let got = listed.map { ws in
            reuse.row(ws, inbox: inbox, selected: selected, canArchive: canArchive) { make(ws, inbox, selected: selected) }
        }
        reuse.end(version: version)
        let want = listed.map { ws in (WorkspacesListModel.rowID(ws.id), WorkspacesListItem.row(make(ws, inbox, selected: selected))) }
        return (got, want)
    }

    /// Random changes a Mac's tree makes (rows come, go, move, change title, status, pin and group; the selection
    /// moves): every build's rows are a whole build's.
    @Test(arguments: [1, 2, 3, 4])
    func reusedRowsAreTheRowsAWholeBuildMakes(_ seed: Int) {
        var random = Seeded(state: UInt64(seed))
        var rows = Self.rows(120)
        var next = 1000
        var selected: String?
        let reuse = WorkspacesListRowReuse()
        for step in 0..<150 {
            for _ in 0..<Int.random(in: 1...3, using: &random) {
                let at = Int.random(in: 0..<rows.count, using: &random)
                switch Int.random(in: 0..<9, using: &random) {
                case 0:
                    let mac = Self.macs[Int.random(in: 0..<2, using: &random)].id
                    rows.insert(Self.row(next, mac: mac, place: (rows[at].sidebarIndex ?? 0) - 1), at: at)
                    next += 1
                case 1 where rows.count > 20: rows.remove(at: at)
                case 2: rows[at].title += Bool.random(using: &random) ? "x" : "y"
                case 3: rows[at].isWorking.toggle()
                case 4: rows[at].needsAttention.toggle()
                case 5:
                    rows[at].isPinned.toggle()
                    rows[at].pinIndex = rows[at].isPinned ? Int.random(in: 0..<5, using: &random) : nil
                case 6: rows[at].group = Bool.random(using: &random) ? Self.groups[at % 2] : nil
                case 7: rows[at].sidebarIndex = Int.random(in: -2000...200_000, using: &random)
                default: selected = Bool.random(using: &random) ? rows[at].id : nil
                }
            }
            let built = Self.build(reuse, rows, selected: selected, version: step)
            #expect(built.got.map(\.0) == built.want.map(\.0), "seed \(seed), step \(step): ids")
            for (got, want) in zip(built.got, built.want) where got.1 != want.1 {
                Issue.record("seed \(seed), step \(step): \(got.0) is not the row a whole build makes")
            }
        }
        #expect(reuse.reused > reuse.made, "reused \(reuse.reused), made \(reuse.made)")
    }

    /// One workspace more at the top of the Mac's order, then gone again, in 2000 rows: the new row, and the rows
    /// whose Move Up / Down changed, are modelled; the rest are handed back.
    @Test func oneRowComingAndGoingModelsAFewRowsOf2000() {
        var rows = Self.rows(2000)
        let reuse = WorkspacesListRowReuse()
        let first = Self.build(reuse, rows, selected: nil, version: 1)
        #expect(reuse.made == first.want.count && reuse.reused == 0)

        var made = reuse.made
        rows.insert(Self.row(5000, mac: "m1", place: -1), at: 0)
        var built = Self.build(reuse, rows, selected: nil, version: 2)
        #expect(built.got.map(\.0) == built.want.map(\.0))
        #expect(reuse.made - made <= 3, "rows modelled for one new row: \(reuse.made - made)")

        made = reuse.made
        rows.removeFirst()
        built = Self.build(reuse, rows, selected: nil, version: 3)
        #expect(built.got.map(\.0) == built.want.map(\.0))
        #expect(reuse.made - made <= 2, "rows modelled for one row gone: \(reuse.made - made)")

        made = reuse.made
        rows[1500].title = "renamed"
        built = Self.build(reuse, rows, selected: nil, version: 4)
        #expect(reuse.made - made == 1, "rows modelled for one new title: \(reuse.made - made)")
        for (got, want) in zip(built.got, built.want) { #expect(got.1 == want.1) }
    }

    /// Twenty rows gone at once (past the few looked for near the last one): still found by their places.
    @Test func manyRowsGoneAtOnceStillReuseTheRest() {
        var rows = Self.rows(2000)
        let reuse = WorkspacesListRowReuse()
        _ = Self.build(reuse, rows, selected: nil, version: 1)
        let made = reuse.made
        rows.removeSubrange(100..<130)
        let built = Self.build(reuse, rows, selected: nil, version: 2)
        #expect(built.got.map(\.0) == built.want.map(\.0))
        // The first row after the gap, and the ends of the Move Up / Down runs the gap cut into.
        #expect(reuse.made - made <= 12, "rows modelled: \(reuse.made - made)")
    }

    /// A build that reused rows names what changed from the owner's last model: the rows it modelled, the rows the
    /// owner patched since, and every item that is not a row; none after a model it does not know.
    @Test func aReusedBuildNamesTheItemsItChanged() throws {
        var rows = Self.rows(300)
        let reuse = WorkspacesListRowReuse()
        _ = Self.build(reuse, rows, selected: nil, version: 1)
        reuse.patched([WorkspacesListModel.rowID("w7")], from: 1, to: 2)
        rows.insert(Self.row(9000, mac: "m1", place: -1), at: 0)
        let inbox = WorkspaceInbox(scope: .all, macs: Self.macs, workspaces: rows)
        reuse.begin(Self.basis(inbox), inbox: inbox)
        for ws in inbox.needsYou + inbox.pinned + inbox.recent {
            _ = reuse.row(ws, inbox: inbox, selected: nil, canArchive: Self.canArchive) { Self.make(ws, inbox, selected: nil) }
        }
        reuse.noteOther("title.recent")
        let changed = try #require(reuse.changedItems())
        #expect(changed.from == 2)
        #expect(changed.items.contains(WorkspacesListModel.rowID("w9000")))
        #expect(changed.items.contains(WorkspacesListModel.rowID("w7")))
        #expect(changed.items.contains("title.recent"))
        #expect(changed.items.count < 10, "\(changed.items.count) items")
        reuse.end(version: 3)

        // A model patched from one this did not see: the next build compares whole.
        reuse.patched([], from: 7, to: 8)
        reuse.begin(Self.basis(inbox), inbox: inbox)
        #expect(reuse.changedItems()?.from == nil)
        reuse.end(version: 9)
    }
}
