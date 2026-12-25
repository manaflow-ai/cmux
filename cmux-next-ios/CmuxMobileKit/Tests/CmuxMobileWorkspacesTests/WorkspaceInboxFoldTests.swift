import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Collapse / Expand Workspace Group on the phone folds every member's group in place: an update
/// of the inbox, not a whole build (6 ms a fold at 5,000 rows, list bench 2026-12-20), and the
/// group's header shows the fold. An update that swapped only the member rows left a tapped
/// header on its old fold, so the tap did nothing (2026-12-03): each run's group is the fold too.
@MainActor
@Suite struct WorkspaceInboxFoldTests {
    typealias Patch = WorkspaceInboxPatchTests

    /// A fold and an unfold at 5,000 rows: each is an update reading the group's rows, its run's
    /// header shows it, the list's model is told to build again, and it is the inbox a whole build makes.
    @Test func aFoldIsAnUpdateAndItsHeaderShowsIt() {
        let store = Patch.store(WorkspaceInboxFindTests.macOrdered(5_000))
        let memo = WorkspaceInbox.Memo()
        func section(_ inbox: WorkspaceInbox) -> RecentSection? { inbox.recentSections.first { $0.group?.id == "g250" } }
        let members = store.workspaces.filter { $0.group?.id == "g250" }
        #expect(members.count == 4)
        #expect(section(memo.inbox(Patch.input(store, memo)))?.group?.isCollapsed == false)
        for collapsed in [true, false] {
            let whole = memo.wholeBuilds, patches = memo.patches, read = memo.rowsEvaluated
            store.setGroupCollapsed("g250", on: "m1", collapsed)
            let inbox = memo.inbox(Patch.input(store, memo))
            #expect(memo.wholeBuilds == whole, "a fold built the whole inbox")
            #expect(memo.patches == patches + 1)
            #expect(memo.rowsEvaluated - read <= members.count)
            #expect(section(inbox)?.group?.isCollapsed == collapsed, "the header does not show the fold")
            for ws in members { #expect(inbox.workspace(ws.id)?.group?.isCollapsed == collapsed) }
            // The header and the rows it hides change: an update the list's model folds (the Metal list's) or builds
            // whole (the UIKit list's), never a patch of rows in place.
            #expect(memo.lastPatch?.folded == true && memo.lastPatch?.moved == false && memo.lastPatchedRows == nil)
            #expect(memo.lastPatch?.rows == Set(members.map(\.id)))
            #expect(inbox == WorkspaceInbox(scope: .all, macs: Patch.macs, workspaces: store.workspaces))
        }
    }

    /// A rename or a new color is not a fold: it still builds whole (the header's name and color).
    @Test func aRenameStillBuildsWhole() {
        let store = Patch.store(WorkspaceInboxFindTests.macOrdered(200))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Patch.input(store, memo))
        let whole = memo.wholeBuilds
        var next = store.workspaces
        for index in next.indices where next[index].group?.id == "g3" { next[index].group?.name = "Shipped" }
        store.workspaces = next
        let inbox = memo.inbox(Patch.input(store, memo))
        #expect(memo.wholeBuilds == whole + 1)
        #expect(inbox.recentSections.first { $0.group?.id == "g3" }?.group?.name == "Shipped")
    }

    /// Folds and opens of random groups, among agents asking and being answered (rows leaving and
    /// joining runs, a run's first row among them) and in-place changes, on two online Macs in their
    /// own order: each of 300 is an update, and after each the inbox is the one a whole build makes.
    @Test func foldsAmongLiveUpdatesAreTheWholeBuild() {
        let store = Patch.store(WorkspaceInboxFindTests.macOrdered(240, macs: ["m1", "m2"]))
        let memo = WorkspaceInbox.Memo()
        _ = memo.inbox(Patch.input(store, memo))
        var random = Patch.Generator(state: 23)
        var folds = 0
        for round in 0..<300 {
            if random.next(3) == 0 {
                let row = store.workspaces[random.next(store.workspaces.count)]
                if let group = row.group {
                    store.setGroupCollapsed(group.id, on: row.macID, !group.isCollapsed)
                    folds += 1
                }
            }
            var changed: [Workspace] = []
            for _ in 0..<random.next(3) {
                var row = store.workspaces[random.next(store.workspaces.count)]
                guard !changed.contains(where: { $0.id == row.id }) else { continue }
                if random.next(2) == 0 { row.needsAttention.toggle() } else { row.title = "agent r\(round)" }
                changed.append(row)
            }
            for macID in Set(changed.map(\.macID)) {
                store.updateWorkspaces(macID: macID, rows: changed.filter { $0.macID == macID })
            }
            let inbox = memo.inbox(Patch.input(store, memo))
            let whole = WorkspaceInbox(scope: .all, macs: Patch.macs, workspaces: store.workspaces)
            #expect(inbox == whole, "round \(round): the updated inbox differs from a whole build")
            if inbox != whole { return }
        }
        #expect(folds > 20, "folds: \(folds)")
        #expect(memo.wholeBuilds == 1, "updates were built whole: \(memo.wholeBuilds) whole builds")
    }
}
