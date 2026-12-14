import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// A reader who drags the scroll indicator of a chat as long as all its turns (`ChatListLength`,
/// the `chat.indicator` switch) goes to a place far from the window: the window becomes the page
/// of turns there, the turns between change sides on disk without passing through memory, and
/// every turn is still there, once, in order (Aziz, 2026-12-07: the chat's scroll knob should be
/// as accurate as the Workspaces list's).
@MainActor
@Suite(.serialized) struct AgentChatSeekTests {
    static func store() -> AgentChatStore {
        let store = AgentChatSpillTests.store()
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentseek-\(UUID().uuidString)")
        store.makeNewerSpill = { RowSpill(directory: directory, pageSize: 20, maxRows: 100_000) }
        return store
    }

    static func landed(_ store: AgentChatStore) async {
        let end = ContinuousClock.now + .seconds(10)
        while store.isSeeking || store.isLoadingNewer, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
    }

    static func number(_ turn: AgentTurn?) -> Int { turn.flatMap { Int($0.id.dropFirst()) } ?? -1 }

    @Test func aSeekUpAndThenDownShowsThePageThereAndLosesNoTurn() async throws {
        let store = Self.store()
        AgentChatSpillTests.fill(store, count: 600)
        let original = store.turns
        #expect(store.spillOlder(keeping: AgentChatStore.windowKeep) == 520)

        // Up, to the hundredth turn: far above the window, among the turns on disk.
        #expect(store.seek(toHeld: 100))
        #expect(store.isSeeking)
        await Self.landed(store)
        var first = Self.number(store.shownTurns.first)
        #expect(first <= 100 && first > 80, "the page starts at or just before the place: \(first)")
        #expect(store.turnsOnDisk == first)
        #expect(store.shownTurns.count == 20)
        // One page and the newest turns: nothing the seek passed stayed in memory.
        #expect(store.turns.count == 20 + AgentChatStore.liveKeep)
        #expect(store.turnsSeen == 600)
        // A place outside the turns fails here by name: an index out of range inside #expect
        // kills the whole test process instead (a simulator run, 2026-12-13).
        try #require(first >= original.startIndex && first + 20 <= original.endIndex, "the page is inside the turns: \(first)")
        #expect(Array(store.shownTurns) == Array(original[first..<(first + 20)]))

        // Down, to the four hundredth: among the turns on disk after the window.
        #expect(store.seek(toHeld: 400))
        await Self.landed(store)
        first = Self.number(store.shownTurns.first)
        #expect(first <= 400 && first > 380, "the page starts at or just before the place: \(first)")
        #expect(store.turnsOnDisk == first)
        #expect(store.turns.count == 20 + AgentChatStore.liveKeep)
        #expect(store.turnsSeen == 600)
        try #require(first >= original.startIndex && first + 20 <= original.endIndex, "the page is inside the turns: \(first)")
        #expect(Array(store.shownTurns) == Array(original[first..<(first + 20)]))

        // A place inside the window, or next to it, is no seek: the list's own paging reaches it.
        #expect(!store.seek(toHeld: first + 5))
        #expect(!store.seek(toHeld: first + 25))

        // Back at the newest turn, every turn reads back in order.
        store.collapseToNewest()
        #expect(store.newerOnDisk == 0)
        while store.turnsOnDisk > 0 { await store.loadEarlierFromDisk() }
        #expect(store.turns == original)
    }

    /// A page already on its way is not crossed by a seek, and a seek is not crossed by a page.
    @Test func aSeekWaitsItsTurn() async {
        let store = Self.store()
        AgentChatSpillTests.fill(store, count: 400)
        store.spillOlder(keeping: AgentChatStore.windowKeep)
        #expect(store.seek(toHeld: 40))
        #expect(!store.seek(toHeld: 200))
        store.loadEarlier()
        #expect(!store.isLoadingEarlier)
        await Self.landed(store)
        #expect(Self.number(store.shownTurns.first) == 40)
        #expect(store.turnsSeen == 400)
    }
}
