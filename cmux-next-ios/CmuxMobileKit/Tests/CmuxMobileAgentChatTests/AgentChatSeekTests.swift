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

    /// The seek's own task, awaited: no wall-clock bound. Polling `isSeeking` for 10 s ran out in the full
    /// simulator run, where every @MainActor suite shares the main actor with the seek's hop back to it, and the
    /// test then read a window the seek had not filled yet (first -1, nothing shown; pr pipeline / ios on base and
    /// cmux#83274, 2026-12-13/14). Alone, the same test passed. A seek that never ends is the hung-test watchdog's.
    static func landed(_ store: AgentChatStore) async {
        await store.seekTask?.value
        #expect(!store.isSeeking && !store.isLoadingNewer, "the seek ended with a page still on its way")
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

    /// Jump to top in the store (Aziz, 2026-12-15): with turns still on the Mac before the oldest one
    /// read, the window becomes the oldest page this phone holds, off its disk, and nothing is asked
    /// of the Mac (no older page, no first page). Before, `collapseToOldest` refused while the Mac had
    /// older turns, and the jump read the chat's first page from the Mac or went through every page.
    @Test func theJumpToTheTopShowsTheOldestPageReadAndAsksTheMacForNothing() async throws {
        final class Counting: AgentSessionSource {
            let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
            var asks = 0
            var firstPageAsks = 0
            func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
            func send(_ intent: AgentClientIntent) {}
            func loadEarlierHistory() { asks += 1 }
            func loadFirstPage() { firstPageAsks += 1 }
            var readsFirstPage: Bool { true }
        }
        let source = Counting()
        let store = AgentChatStore(source: source)
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentjumptop-\(UUID().uuidString)")
        store.makeSpill = { RowSpill(directory: directory, pageSize: 20, maxRows: 100_000) }
        store.makeNewerSpill = { RowSpill(directory: directory.appending(path: "newer"), pageSize: 20, maxRows: 100_000) }
        // t0 to t99 are on the Mac; the reader read t100 to t399, and t100 to t319 went to disk.
        store.apply(.earlierHistory(true))
        AgentChatSpillTests.fill(store, count: 300, from: 100)
        let original = store.turns
        #expect(store.spillOlder(keeping: AgentChatStore.windowKeep) == 220)
        #expect(store.earlierOnMac)
        #expect(store.oldestOnDisk, "the oldest turn read is on disk, whatever the Mac still has")
        #expect(source.firstPageAsks == 0, "nothing reads the chat's first page at the open")

        #expect(store.collapseToOldest())
        for _ in 0 ..< 500 where store.isLoadingNewer { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!store.isLoadingNewer)
        #expect(store.shownTurns.first?.id == "t100", "the window starts at the oldest turn read: \(store.shownTurns.first?.id ?? "-")")
        #expect(store.turnsOnDisk == 0)
        #expect(!store.oldestOnDisk)
        #expect(store.hasEarlierHistory, "t0 to t99 are still on the Mac")
        #expect(store.earlierOnMac)
        #expect(store.turnsSeen == 300, "every turn read is held")
        #expect(source.asks == 0, "nothing was asked of the Mac")
        #expect(source.firstPageAsks == 0)
        try #require(store.shownTurns.count == 20)
        #expect(Array(store.shownTurns) == Array(original[0 ..< 20]))

        // The reader's own paging up from there reads the Mac's page before, as from any page.
        store.loadEarlier()
        #expect(source.asks == 1)
    }
}
