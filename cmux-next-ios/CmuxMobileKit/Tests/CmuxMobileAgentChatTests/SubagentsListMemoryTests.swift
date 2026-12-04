#if os(iOS) && DEBUG
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit

/// #72315 review (Med): the Subagents list put every subagent on `PagedList(items:)`, so it held
/// every row (no memory window, MEM-CAP) and rebuilt every row on each body pass. It reads a
/// windowed ``PagedListModel`` now: at most ``SubagentsList/window`` rows in memory, one diff per
/// change of the store.
@MainActor
@Suite(.serialized) struct SubagentsListMemoryTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    static func store(_ count: Int, state: AgentSubagent.State = .completed) -> AgentChatStore {
        let store = AgentChatStore(source: SubagentListsCoalesceTests.Silent())
        store.nextFrame = nil
        for index in 0..<count {
            store.apply(.subagent(AgentSubagentChange(id: "a\(index)", name: "a\(index)", task: "task \(index)", state: state, at: Self.at)))
        }
        return store
    }

    static func drain(_ model: PagedListModel<SubagentsListItem>) async {
        for _ in 0..<4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    /// 10,000 subagents read to the end: every one listed once, in order, with at most the window
    /// in memory at any point.
    @Test func tenThousandSubagentsReadToTheEndHoldAWindow() async {
        let store = Self.store(10_000)
        let list = SubagentsList(store: store)
        let model = list.model
        #expect(model.phase == .loaded, "the first page is on hand when the list is made")
        #expect(model.items.count == SubagentsList.pageSize)
        var most = model.valuesInMemory
        var seen: [String] = []
        var seenSet = Set<String>()
        // The first page is read as the list is made: its rows count before any page moves the window.
        for row in model.items where seenSet.insert(row.id).inserted { seen.append(row.id) }
        for _ in 0..<2_000 where model.edge != .end || model.items.last?.id != "a9999" {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await Self.drain(model)
            for row in model.items where seenSet.insert(row.id).inserted { seen.append(row.id) }
            most = max(most, model.valuesInMemory)
        }
        print("SUBAGENTS-MEMORY total \(model.total), seen \(seen.count), most in memory \(most)")
        #expect(model.total == 10_000)
        #expect(seen == (0..<10_000).map { "a\($0)" }, "not every subagent, or not in the list's order")
        #expect(most <= SubagentsList.window, "\(most) rows in memory with a window of \(SubagentsList.window)")
    }

    /// One subagent's state change is one diff, applied to its row (finished subagents, so no
    /// running clock changes the others' durations).
    @Test func aStateChangeIsOneDiff() async {
        let store = Self.store(60)
        let list = SubagentsList(store: store)
        let run = Task { await list.run() }
        defer { run.cancel() }
        for _ in 0..<50 { await Task.yield() }
        let diffs = list.source.diffs
        store.apply(.subagent(AgentSubagentChange(id: "a30", state: .failed, at: Self.at)))
        for _ in 0..<100 where list.model.items.first(where: { $0.id == "a30" })?.state != .failed {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(list.model.items.first { $0.id == "a30" }?.state == .failed, "the row shows the new state")
        #expect(list.source.diffs == diffs + 1, "one diff per change of the store (\(list.source.diffs - diffs))")
        let again = list.source.diff()
        #expect(again.isEmpty, "nothing left to apply")
    }

    /// A subagent started under a parent in the list lands right after it (nested), and one that
    /// is gone leaves.
    @Test func newAndGoneSubagentsFollowTheStore() async {
        let store = Self.store(5)
        let list = SubagentsList(store: store)
        let run = Task { await list.run() }
        defer { run.cancel() }
        store.apply(.subagent(AgentSubagentChange(id: "a1-x", parent: "a1", name: "x", state: .running, at: Self.at)))
        let want = ["a0", "a1", "a1-x", "a2", "a3", "a4"]
        for _ in 0..<100 where list.model.items.map(\.id) != want { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(list.model.items.map(\.id) == want)
        #expect(list.model.items.first { $0.id == "a1-x" }?.depth == 1)
    }

    /// Read to the end, then back to the top: each step shows a run of rows in the list's order,
    /// never more than the window in memory, and a row edited while it was on disk (the reader at
    /// the end) shows its edit when it comes back into the window.
    @Test func backToTheTopFromTheEndKeepsOrderAndTheWindowAndShowsAnEditMadeOnDisk() async throws {
        let store = Self.store(400)
        let list = SubagentsList(store: store)
        let model = list.model
        let run = Task { await list.run() }
        defer { run.cancel() }
        for _ in 0..<50 { await Task.yield() }
        var most = model.valuesInMemory
        for _ in 0..<200 where model.edge != .end || model.items.last?.id != "a399" {
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await Self.drain(model)
            most = max(most, model.valuesInMemory)
        }
        #expect(model.items.last?.id == "a399", "the reader reached the end")
        #expect(model.total == 400)
        #expect(!model.items.contains { $0.id == "a5" }, "a5 left the window for the disk")

        // a5 fails while it is on disk.
        let diffs = list.source.diffs
        store.apply(.subagent(AgentSubagentChange(id: "a5", state: .failed, at: Self.at)))
        for _ in 0..<200 where list.source.diffs == diffs { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(list.source.diffs == diffs + 1, "the edit was diffed")
        // The diff's batch is applied on the next main-queue turn; then the disk takes the value.
        for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(5)) }
        await Self.drain(model)

        // Back toward a0, a window move at a time.
        var top = try #require(model.items.first.flatMap { Int($0.id.dropFirst()) })
        for _ in 0..<400 where model.items.first?.id != "a0" {
            if let first = model.items.first { model.reading(first.id) }
            model.loadNewer()
            await Self.drain(model)
            most = max(most, model.valuesInMemory)
            let ids = model.items.map(\.id)
            guard let head = ids.first.flatMap({ Int($0.dropFirst()) }) else { continue }
            #expect(ids == (head..<(head + ids.count)).map { "a\($0)" }, "the rows shown are not a run in the list's order: \(ids.prefix(3))…")
            #expect(head <= top, "the window moved away from the top (a\(head) after a\(top))")
            top = head
        }
        #expect(model.items.first?.id == "a0", "the reader got back to the top")
        #expect(model.newerEdge == .end)
        #expect(model.items.first { $0.id == "a5" }?.state == .failed, "the edit made while a5 was on disk shows")
        #expect(most <= SubagentsList.window, "\(most) rows in memory with a window of \(SubagentsList.window)")
    }

    struct Row: Identifiable, Hashable, Codable, Sendable {
        let id: String
        var text: String
    }

    @MainActor @Observable final class Rows {
        var all: [Row]
        /// Times the rows were built (read through the source's closure).
        @ObservationIgnored var builds = 0
        init(_ count: Int) { all = (0..<count).map { Row(id: "r\($0)", text: "row \($0)") } }
    }

    static func mainTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    /// #73127 review (P2): an unread row moving above read rows took every read row after it out
    /// "to be listed again by its page", but the next page read on after the cursor the list kept
    /// (the last read row), so those rows never came back. Red on base: r2…r99 are missing.
    @Test func rowsTakenOutForAnUnreadRowComeBackWithTheNextPage() async {
        let rows = Rows(200)
        let source = LiveRowsSource<Row>(rows: { rows.all }, pageSize: 100)
        let model = PagedListModel(direction: .down, source: source)
        #expect(model.items.count == 100, "the first page is r0…r99")
        // r150, not read yet, moves under r1 (a subagent re-parented under a1).
        let moved = rows.all.remove(at: 150)
        rows.all.insert(moved, at: 2)
        model.receive(source.diff())
        await Self.mainTurn()
        #expect(model.items.map(\.id) == ["r0", "r1"], "the read rows after r150 wait for its page")
        for _ in 0..<10 where model.edge != .end { await model.loadMore() }
        #expect(model.edge == .end)
        let want = rows.all.map(\.id)
        let got = model.items.map(\.id)
        #expect(got == want, "\(want.count - got.count) rows never came back; got \(got.prefix(4))…")
        // The model holds its source weakly.
        withExtendedLifetime(source) {}
    }

    /// #73127 review (P3): following the rows read them all once only to observe them, then the
    /// diff read them all again: two builds of every row per change. Red on base: 2 per change.
    @Test(.timeLimit(.minutes(1))) func aChangeBuildsTheRowsOnce() async {
        let rows = Rows(30)
        let source = LiveRowsSource<Row>(rows: { rows.builds += 1; return rows.all }, pageSize: 50)
        _ = source.firstPageNow()
        let stream = source.changes()
        var before = rows.builds
        rows.all[0].text = "edited 0"
        var batches = 0
        for await batch in stream {
            #expect(batch.count == 1, "one edit, one change")
            #expect(rows.builds - before == 1, "change \(batches): the rows were built \(rows.builds - before) times")
            batches += 1
            if batches == 3 { break }
            before = rows.builds
            rows.all[batches].text = "edited \(batches)"
        }
        #expect(batches == 3)
        // The stream's observation holds its source weakly.
        withExtendedLifetime(source) {}
    }
}
#endif
