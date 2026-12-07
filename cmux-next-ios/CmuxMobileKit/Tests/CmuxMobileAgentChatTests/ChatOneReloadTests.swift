#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz's iPhone 16 Plus, 2026-12-07, a fling through a 600-turn chat beside a streaming answer:
/// 50 to 150 reloads of the list a second, each one's cost the rows in memory (0.9 ms at 500 rows,
/// 5 ms at 2,000), and a 114 ms frame at Jump to bottom. A change now makes the reload it needs
/// and no other: a token far from a moving reader makes none, a reload that finds nothing changed
/// leaves the list alone, and the chat's newest turns keep their rows while the list ends before
/// them. The real store, row builder and list; the fling itself is the scroll bench's.
@MainActor
@Suite(.serialized) struct ChatOneReloadTests {
    private func until(_ seconds: Double, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// A chat of `count` finished turns and one that streams, in a list every turn has gone into.
    private func settled(_ count: Int) async throws -> (store: AgentChatStore, surface: AgentChatSurface, list: ChatTranscriptList) {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<count).flatMap { SmoothChatTests.turn($0) } + SmoothChatTests.turn(count, finished: false)))
        let surface = AgentChatSurface()
        let list = ChatTranscriptList(store: store, surface: surface)
        list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        list.boundsMayHaveChanged()
        try await until(20) {
            list.collectionView.layoutIfNeeded()
            return list.steadyWaitingTurns == 0 && list.steadyWaitingBelow == 0
        }
        try #require(list.steadyWaitingTurns == 0, "every turn is in the list (\(list.steadyWaitingTurns) wait)")
        return (store, surface, list)
    }

    @Test func aTokenIsNotAChangeOfStructure() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<5).flatMap { SmoothChatTests.turn($0) } + SmoothChatTests.turn(5, finished: false)))
        let structure = store.structureRevision
        let revision = store.revision
        store.apply(.update(.agentMessageChunk(text: " more words", messageId: "m5")))
        #expect(store.revision != revision)
        #expect(store.structureRevision == structure, "more of the running answer changes its text only")
        store.apply(.turnResult(turnId: "t5", status: .completed, errorText: nil, at: SmoothChatTests.at))
        #expect(store.structureRevision != structure, "a turn that ends is a change the list shows")
    }

    @Test func turnsKeptOutOfTheListAreNotBuiltAgainWhenTheyComeBack() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.apply(.batch((0..<40).flatMap { SmoothChatTests.turn($0) }))
        let builder = ChatTranscriptBuilder(diffs: ChatDiffCache())
        let kept = store.turns[10...].map(\.id)
        builder.keeps = { kept }
        func build(_ turns: [AgentTurn]) { _ = builder.build(turns: turns, pendingPermission: nil, askOpen: false, permissionBarHidden: false) }
        build(store.turns)
        #expect(builder.turnBuilds == 40)
        // The list ends before the newest turns for a while (the reader scrolled up, they stay in memory).
        for _ in 0..<3 { build(Array(store.turns[..<10])) }
        build(store.turns)
        // Only the turn that was the list's last for a while changed (its place in the list did), twice.
        #expect(builder.turnBuilds == 42, "the kept turns were built again: \(builder.turnBuilds) builds")
    }

    @Test func aReloadThatFindsNothingChangedLeavesTheListAlone() async throws {
        let (_, _, list) = try await settled(20)
        let weighed = list.rowsWeighed
        let snapshots = list.snapshotApplies
        let same = list.reloadsSame
        list.reload()
        list.reload()
        #expect(list.reloadsSame == same + 2)
        #expect(list.rowsWeighed == weighed)
        #expect(list.snapshotApplies == snapshots)
    }

    @Test func aTokenFarFromAMovingReaderMakesNoReloadUntilTheyNearIt() async throws {
        let (store, surface, list) = try await settled(60)
        surface.following = false
        let view = list.collectionView
        try #require(list.layout.contentHeight > 6 * view.bounds.height, "the chat is \(list.layout.contentHeight) pt")
        // The reader is at the top, far from the running answer, and the list moves.
        view.contentOffset.y = 1
        list.scrollViewDidScroll(view)
        let applies = list.applies
        let deferred = list.reloadsDeferred
        store.apply(.update(.agentMessageChunk(text: " more words", messageId: "m60")))
        for _ in 0..<8 { await Task.yield() }
        #expect(list.applies == applies, "a token far from a moving reader reloaded the list")
        #expect(list.reloadsDeferred == deferred + 1)
        // They scroll down to the answer: it shows what arrived.
        view.contentOffset.y = max(0, list.layout.contentHeight - view.bounds.height)
        list.scrollViewDidScroll(view)
        #expect(list.applies > applies, "the token shows when the reader nears the answer")
    }
}
#endif
