import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// What a store's writes report to the sidebar's row changes (`WorkspaceRowChanges`), collected per report.
@MainActor
final class RowReports {
    let rows = WorkspaceRowChanges()
    /// Each report since the last ``during(_:)`` began: its workspace ids sorted, or `["*<cause>"]` for all rows.
    private(set) var reports: [[String]] = []

    init() {
        rows.add(self) { [weak self] change in
            switch change {
            case .workspaces(let ids): self?.reports.append(ids.sorted())
            case .all(let cause): self?.reports.append(["*\(cause)"])
            }
        }
    }

    /// The reports `body` published.
    func during(_ body: () throws -> Void) rethrows -> [[String]] {
        reports = []
        try body()
        return reports
    }
}

/// The tree the row change suites share: workspace `w` (1-based) has key `w<w>`, handle `w`, resource `ws_<w>`, one
/// screen `w` (`screen_<w>`) with one pane `w * 10` (`pane_<w>`) of two tabs on surfaces `w * 100` and `w * 100 + 1`
/// (`tab_<w>_<j>`, terminal `term_<w>_<j>`).
@MainActor
enum RowTree {
    static func key(_ w: Int) -> String { "w\(w)" }
    static func surface(_ w: Int, _ j: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(w * 100 + j)) }
    static func pane(_ w: Int) -> PaneID { PaneID(rawValue: UInt64(w * 10)) }

    static func tab(_ w: Int, _ j: Int) -> TabSnapshot {
        TabSnapshot(surface: surface(w, j), tabResourceID: ResourceID(rawValue: "tab_\(w)_\(j)"),
                    terminalResourceID: ResourceID(rawValue: "term_\(w)_\(j)"), title: "shell \(w).\(j)")
    }

    static func workspace(_ w: Int) -> WorkspaceSnapshot {
        let pane = PaneSnapshot(id: Self.pane(w), resourceID: ResourceID(rawValue: "pane_\(w)"), tabs: [tab(w, 0), tab(w, 1)])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(w)), resourceID: ResourceID(rawValue: "screen_\(w)"), active: true,
                                    layout: .leaf(pane.id), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(w)), key: WorkspaceKey(rawValue: key(w)),
                                 resourceID: ResourceID(rawValue: "ws_\(w)"), name: "workspace \(w)", screens: [screen])
    }

    static func tree(_ count: Int = 3) -> DaemonTree {
        DaemonTree(workspaces: (1...count).map(workspace))
    }

    /// A store that shows ``tree(_:)`` and reports to `reports`.
    static func store(_ reports: RowReports, count: Int = 3) -> DaemonStore {
        let store = DaemonStore(rows: reports.rows)
        store.apply(snapshot: tree(count))
        return store
    }

    /// ``tree(_:)`` with workspace `w` changed by `change`.
    static func tree(_ count: Int = 3, changing w: Int, _ change: (inout WorkspaceSnapshot) -> Void) -> DaemonTree {
        var tree = tree(count)
        change(&tree.workspaces[w - 1])
        return tree
    }
}

extension RowReports {
    /// The snapshot `tree` is ONE report that names exactly `names`; the same snapshot again reports nothing.
    func expectSnapshot(_ tree: DaemonTree, in store: DaemonStore, names: [String], _ what: String,
                        sourceLocation: SourceLocation = #_sourceLocation) {
        let first = during { store.apply(snapshot: tree) }
        #expect(first == [names.sorted()], "\(what): reported \(first), not one report of \(names)", sourceLocation: sourceLocation)
        let again = during { store.apply(snapshot: tree) }
        #expect(again.isEmpty, "\(what), applied again as it is: reported \(again)", sourceLocation: sourceLocation)
    }

    /// `write` is ONE report that names exactly `names`; `write` again (it changes nothing now) reports nothing.
    func expectWrite(names: [String], _ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ write: () throws -> Void) rethrows {
        let first = try during(write)
        #expect(first == [names.sorted()], "\(what): reported \(first), not one report of \(names)", sourceLocation: sourceLocation)
        let again = try during(write)
        #expect(again.isEmpty, "\(what), written again as it is: reported \(again)", sourceLocation: sourceLocation)
    }
}
