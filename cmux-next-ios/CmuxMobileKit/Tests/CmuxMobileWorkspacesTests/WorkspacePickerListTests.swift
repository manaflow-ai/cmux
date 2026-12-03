#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Observation
import Testing
@testable import CmuxMobileWorkspaces

/// Move Tab to Workspace… lists every other workspace on the Mac (no cap, gap audit B): on the
/// shared list it reads them a page at a time, holds at most ``WorkspacePickerList/window`` rows
/// in memory with 10,000 workspaces, and follows workspaces that come, go, move or change.
@MainActor
@Suite(.serialized) struct WorkspacePickerListTests {
    @MainActor @Observable final class Workspaces {
        var all: [Workspace]
        init(_ count: Int) { all = (0..<count).map(Self.make) }
        static func make(_ index: Int) -> Workspace {
            Workspace(id: "ws-\(index)", macID: "mac-1", title: "Workspace \(index)", directory: "~/Development/project-\(index)",
                      tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000))
        }
    }

    static func drain(_ model: PagedListModel<WorkspacePickerRow>) async {
        for _ in 0..<4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    @Test func tenThousandWorkspacesReadToTheEndHoldAWindow() async {
        let workspaces = Workspaces(10_000)
        let list = WorkspacePickerList(workspaces: { workspaces.all })
        let model = list.model
        await model.loadFirst()
        #expect(model.items.count == WorkspacePickerSource.pageSize, "the first page is \(model.items.count) rows")
        var most = 0
        var seen: [String] = []
        var seenSet = Set<String>()
        for _ in 0..<4_000 where model.edge != .end || model.items.last?.id != "ws-9999" {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await Self.drain(model)
            for row in model.items where seenSet.insert(row.id).inserted { seen.append(row.id) }
            most = max(most, model.valuesInMemory)
        }
        print("PICKER-MEMORY total \(model.total), seen \(seen.count), most in memory \(most)")
        #expect(model.total == 10_000)
        #expect(seen.count == 10_000, "the reader did not reach every workspace")
        #expect(seen == (0..<10_000).map { "ws-\($0)" }, "not in the workspaces' order")
        #expect(most <= WorkspacePickerList.window, "\(most) rows in memory with a window of \(WorkspacePickerList.window)")
        model.showNewest()
        await Self.drain(model)
        #expect(model.items.first?.id == "ws-0")
    }

    /// The picker's rows are the app's workspaces: its first page is there when the list is made
    /// (the sheet draws it in its first frame), not read later from the sheet's task.
    @Test func aNewListStartsWithItsFirstPage() {
        let workspaces = Workspaces(120)
        let list = WorkspacePickerList(workspaces: { workspaces.all })
        // No await: nothing has run but the list's init.
        #expect(list.model.phase == .loaded)
        #expect(list.model.items.map(\.id) == (0..<WorkspacePickerSource.pageSize).map { "ws-\($0)" })
        #expect(list.model.edge == .more, "the rest are read a page at a time")

        let none = WorkspacePickerList(workspaces: { [] })
        #expect(none.model.phase == .loaded, "no other workspace: the empty state at once, not a spinner")
        #expect(none.model.items.isEmpty && none.model.edge == .end)
    }

    /// A workspace that opens between the first page (the sheet's first frame) and the list
    /// following the workspaces (its task) still lists.
    @Test func aWorkspaceOpenedBeforeTheListFollowsLists() async {
        let workspaces = Workspaces(3)
        let list = WorkspacePickerList(workspaces: { workspaces.all })
        workspaces.all.insert(Workspaces.make(9), at: 0)
        let run = Task { await list.run() }
        defer { run.cancel() }
        let want = ["ws-9", "ws-0", "ws-1", "ws-2"]
        for _ in 0..<100 where list.model.items.map(\.id) != want { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.id) == want)
    }

    /// Workspaces that open, close, move or are renamed while the sheet is open show as they are.
    @Test func thePickerFollowsTheWorkspaces() async {
        let workspaces = Workspaces(6)
        let list = WorkspacePickerList(workspaces: { workspaces.all })
        let run = Task { await list.run() }
        defer { run.cancel() }
        for _ in 0..<100 where list.model.items.count < 6 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.id) == ["ws-0", "ws-1", "ws-2", "ws-3", "ws-4", "ws-5"])
        try? await Task.sleep(for: .milliseconds(20))

        var next = workspaces.all
        next.remove(at: 2)                       // ws-2 closes
        next.insert(Workspaces.make(9), at: 0)   // ws-9 opens at the top
        next.insert(Workspaces.make(7), at: 3)   // ws-7 opens in the middle
        let moved = next.remove(at: next.count - 1)
        next.insert(moved, at: 1)                // ws-5 moves up
        next[next.count - 1].title = "Renamed"   // ws-4 is renamed
        workspaces.all = next
        let want = next.map(\.id)
        for _ in 0..<100 where list.model.items.map(\.id) != want { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.id) == want)
        #expect(list.model.items.last?.title == "Renamed")
    }

    /// A page asked for after the row it starts from closed reads on from where that row was.
    @Test func aPageAfterAClosedRowReadsOn() async throws {
        let workspaces = Workspaces(120)
        let source = WorkspacePickerSource(workspaces: { workspaces.all }, pageSize: 50)
        let first = try await source.page(after: nil)
        #expect(first.items.count == 50 && first.nextCursor == "ws-49")
        workspaces.all.removeAll { $0.id == "ws-49" }
        let second = try await source.page(after: first.nextCursor)
        #expect(second.items.first?.id == "ws-50", "the page after a closed row skipped or repeated rows")
        let third = try await source.page(after: second.nextCursor)
        #expect(third.items.last?.id == "ws-119" && third.nextCursor == nil)
    }

    /// #73127 review (P2, the same reading as the Subagents list's): a workspace not read yet moving
    /// above read ones took every read one after it out "to be listed again by its page", but the
    /// next page read on after the last read row, so they never came back. Red on base: ws-2…ws-49
    /// and ws-80 are missing.
    @Test func workspacesTakenOutForAnUnreadOneComeBackWithTheNextPage() async {
        let workspaces = Workspaces(100)
        let list = WorkspacePickerList(workspaces: { workspaces.all })
        let run = Task { await list.run() }
        defer { run.cancel() }
        #expect(list.model.items.count == 50)
        try? await Task.sleep(for: .milliseconds(20))
        let moved = workspaces.all.remove(at: 80)
        workspaces.all.insert(moved, at: 2)
        for _ in 0..<100 where list.model.items.count != 2 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.id) == ["ws-0", "ws-1"], "the read rows after ws-80 wait for its page")
        for _ in 0..<10 where list.model.edge != .end { await list.model.loadMore() }
        let want = workspaces.all.map(\.id)
        let got = list.model.items.map(\.id)
        #expect(got == want, "\(want.count - got.count) workspaces never came back; got \(got.prefix(4))…")
    }
}
#endif
