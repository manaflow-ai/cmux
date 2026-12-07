import CmuxNextCompat
import CmuxNextLayout
import Foundation
import Testing

/// `WindowRegistryStore` names the workspace whose window kind or owner changed (`WorkspaceRowChanges`: its sidebar
/// row reads both), one report per registry transition, and names nothing for a transition that changes no answer.
@MainActor @Suite struct WindowRegistryRowChangesTests {
    /// The reports of `rows`, each sorted.
    @MainActor final class Reports {
        let rows = WorkspaceRowChanges()
        private(set) var reports: [[String]] = []

        init() {
            rows.add(self) { [weak self] change in
                if case .workspaces(let ids) = change { self?.reports.append(ids.sorted()) } else { self?.reports.append(["*"]) }
            }
        }

        func during(_ body: () -> Void) -> [[String]] {
            reports = []
            body()
            return reports
        }
    }

    @Test func aTransitionNamesExactlyTheWorkspacesWhoseAnswerChanged() {
        let reports = Reports(), store = WindowRegistryStore(rows: reports.rows)
        let opened = reports.during { store.apply { $0.openWindow(id: "w1", workspaceIDs: ["a", "b", "c"]) } }
        #expect(opened == [["a", "b", "c"]], "a window that lists three workspaces reported \(opened)")
        // The same list again, a window that comes to the front: no answer changes.
        let same = reports.during {
            store.apply { $0.openWindow(id: "w1", workspaceIDs: ["a", "b", "c"]) }
            store.apply { $0.activate("w1"); return WindowRegistry.Changes() }
        }
        #expect(same.isEmpty, "transitions that change no answer reported \(same)")
        // A second window lists one more workspace: that one alone.
        let second = reports.during { store.apply { $0.openWindow(id: "w2", workspaceIDs: ["d"]) } }
        #expect(second == [["d"]], "a second window's own workspace reported \(second)")
    }

    @Test func anIncognitoWindowNamesItsWorkspacesOnceEach() throws {
        let reports = Reports(), store = WindowRegistryStore(rows: reports.rows)
        store.apply { $0.openWindow(id: "w1", workspaceIDs: ["a"]) }
        // Marked before it lists anything: no workspace's kind changes.
        let marked = reports.during { store.apply { $0.markIncognito("w2"); return WindowRegistry.Changes() } }
        #expect(marked.isEmpty, "a mark with no listed workspace reported \(marked)")
        let listed = reports.during { store.apply { $0.openWindow(id: "w2", workspaceIDs: ["c", "d"]) } }
        #expect(listed == [["c", "d"]], "the incognito window's workspaces reported \(listed)")
        try #require(store.incognitoByWorkspace["c"] == true && store.ownerByWorkspace["d"] == "w2", "fixture: the answers")
        #expect(store.incognitoByWorkspace["a"] == false)
    }
}
