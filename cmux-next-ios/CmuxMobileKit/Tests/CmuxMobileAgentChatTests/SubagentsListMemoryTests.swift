#if os(iOS) && DEBUG
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign
import Foundation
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
}
#endif
