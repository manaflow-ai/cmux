import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A chat that opens on its history shows its composer collapsed at once, whatever the store took
/// after the history. The composer reads it a view update after the history came; read from the
/// store's newest change, the history's own `historyLoading` in between made the composer collapse
/// on its spring, and a chat on its newest row rode the stack down 47 pt after its rows had stood
/// (the chat scroll bench's `openShiftPt` 47 on cold opens, 2026-12-16).
@MainActor
@Suite struct ChatStackStillTests {
    @Test func composerOpensCollapsedAfterAnEventBehindTheHistory() {
        let store = AgentChatStore(source: ChatOpenSnapshotTests.Silent())
        store.apply(.historyLoading(true))
        store.apply(.batch((0..<3).flatMap { ChatOpenSnapshotTests.turn($0) }))
        #expect(ChatStackStill.composerOpensOnHistory(store))
        // The event right behind the history: no longer the store's newest change.
        store.apply(.historyLoading(false))
        #expect(!store.lastChangeWasReplay)
        #expect(ChatStackStill.composerOpensOnHistory(store))
    }

    @Test func aChatThatOpensEmptyStillCollapsesOnItsSpring() {
        let store = AgentChatStore(source: ChatOpenSnapshotTests.Silent())
        store.apply(.historyLoading(true))
        store.apply(.historyLoading(false))
        // Its first turn comes live, not as history.
        for event in ChatOpenSnapshotTests.turn(0) { store.apply(event) }
        #expect(!ChatStackStill.composerOpensOnHistory(store))
    }

    @Test func rowsStillIsTheDefault() {
        #expect(ChatStackStill.isOn)
    }
}
