import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Leo, 2026-12-01: "there may well be hundreds of chats. we need to cap a few dozen based off
/// recency". Before, `AgentSessionDirectory` kept a store (and its live acpmux source, which
/// attaches again on every link up) for every chat touched in a launch: grid cards, Feed
/// replies, Home. These check the cap and simulate Leo's own chat count and recency.
@MainActor
@Suite(.serialized) struct RecentChatCapTests {
    @Test func keepsTheMostRecentlyUsed() {
        var cap = RecentChatCap(limit: 3)
        for key in ["a", "b", "c", "d", "e"] { cap.touch(key) }
        cap.touch("a")
        #expect(cap.evictions(kept: ["a", "b", "c", "d", "e"], exempt: { _ in false }).sorted() == ["b", "c"])
    }

    @Test func exemptKeysNeitherGoNorCount() {
        var cap = RecentChatCap(limit: 2)
        for key in ["pinned", "a", "b", "c"] { cap.touch(key) }
        let drop = cap.evictions(kept: ["pinned", "a", "b", "c"], exempt: { $0 == "pinned" })
        #expect(drop == ["a"], "the oldest unpinned goes; the pinned one, older still, stays")
    }

    @Test func underTheLimitNothingGoes() {
        var cap = RecentChatCap()
        for index in 0..<RecentChatCap.defaultLimit { cap.touch("k\(index)") }
        #expect(cap.evictions(kept: (0..<RecentChatCap.defaultLimit).map { "k\($0)" }, exempt: { _ in false }).isEmpty)
        #expect(RecentChatCap.defaultLimit == 32, "a few dozen")
    }

    // AgentSessionDirectory is iOS-only (the macOS swift test pass has no directory).
    #if os(iOS)
    /// Counts the live sources: one per chat the phone keeps loaded (each attaches on link up).
    final class CountedSource: AgentSessionSource {
        nonisolated(unsafe) static var live = 0
        nonisolated(unsafe) static var made = 0
        let summary: AgentSessionSummary
        init(summary: AgentSessionSummary) {
            self.summary = summary
            Self.live += 1
            Self.made += 1
        }
        deinit { Self.live -= 1 }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    static func summary(_ index: Int) -> AgentSessionSummary {
        AgentSessionSummary(id: "tab\(index)", name: "Chat \(index)", harness: "claude", agentName: "Claude",
                            cwd: "~", workspaceTitle: "w", macName: "m", macID: "mac")
    }

    /// Bytes of reply text a store holds in memory.
    static func heldBytes(_ store: AgentChatStore) -> Int {
        store.turns.reduce(0) { total, turn in
            total + turn.items.reduce(0) { sum, item in
                if case .message(_, let markdown) = item { return sum + markdown.utf8.count }
                return sum
            }
        }
    }

    /// One pass over `count` chats shaped like Leo's (``LeoChatShape``): each touched in his
    /// recency order (oldest first, so the newest is used last), each filled with its own size.
    /// Returns the chats kept and the bytes they hold.
    static func simulate(count: Int) -> (kept: Int, liveSources: Int, bytes: Int, directory: AgentSessionDirectory) {
        CountedSource.live = 0
        let directory = AgentSessionDirectory()
        directory.makeSource = { CountedSource(summary: $0) }
        let shape = LeoChatShape.rows(count: count)
        for (index, row) in shape.enumerated().reversed() {
            let store = directory.store(for: summary(index), pinned: row.pinned)
            if store.turns.isEmpty {
                AgentChatSpillTests.fill(store, count: max(1, row.turns), replyBytes: max(64, row.bytes / max(1, row.turns)))
            }
        }
        let stores = directory.loadedStores
        return (stores.count, CountedSource.live, stores.reduce(0) { $0 + heldBytes($1) }, directory)
    }

    /// Leo's chat count and more (the Mac lists hundreds): the chats kept, their live sources and
    /// their bytes stay flat past the cap however many chats there are.
    @Test func memoryIsFlatAsTheChatCountGrows() {
        var rows: [(count: Int, kept: Int, live: Int, bytes: Int)] = []
        for count in [16, 32, 64, 128, LeoChatShape.count, 500, 1000] {
            let run = Self.simulate(count: count)
            rows.append((count, run.kept, run.liveSources, run.bytes))
            print("recent-chat-cap: chats \(count) kept \(run.kept) live sources \(run.liveSources) held bytes \(run.bytes)")
            withExtendedLifetime(run.directory) {}
        }
        let pinned = LeoChatShape.pinnedCount
        for row in rows {
            #expect(row.kept <= RecentChatCap.defaultLimit + pinned, "at most a few dozen plus pinned at \(row.count) chats")
            #expect(row.live == row.kept, "a dropped chat's source goes with it (no attach on link up)")
        }
        let past = rows.filter { $0.count >= 128 }
        let most = past.map(\.bytes).max() ?? 0, least = past.map(\.bytes).min() ?? 0
        // Flat: past the cap a bigger count only changes which recent chats are kept, not how many.
        #expect(Double(most) <= Double(max(least, 1)) * 1.5, "held bytes flat past the cap: \(past.map(\.bytes))")
        #expect(past.allSatisfy { $0.kept == past[0].kept })
    }

    /// The kept chats are the newest by use; pinned ones stay too; a dropped chat opens again
    /// (its row stayed) with a fresh source, and is then the newest.
    @Test func theNewestAndPinnedStayAndADroppedChatReopens() {
        CountedSource.live = 0
        let directory = AgentSessionDirectory()
        directory.makeSource = { CountedSource(summary: $0) }
        _ = directory.store(for: Self.summary(0), pinned: true)
        for index in 1...100 { _ = directory.store(for: Self.summary(index)) }
        let kept = Set(directory.loadedStores.map(\.summary.id))
        #expect(kept.contains("tab0"), "pinned stays")
        #expect(kept.isSuperset(of: (69...100).map { "tab\($0)" }), "the 32 newest stay")
        #expect(!kept.contains("tab1"))
        #expect(directory.existingStore(id: "tab1", macID: "mac") == nil)
        #expect(CountedSource.live == kept.count)

        let reopened = directory.store(for: Self.summary(1))
        #expect(reopened.summary.id == "tab1")
        #expect(directory.existingStore(id: "tab1", macID: "mac") === reopened, "reopened, and kept as newest")
        #expect(directory.existingStore(id: "tab69", macID: "mac") == nil, "the oldest kept one went for it")
    }

    /// A chat on screen, or holding a draft that came back, is never dropped for recency.
    @Test func aShownChatOrAReturnedDraftStays() {
        let directory = AgentSessionDirectory()
        directory.makeSource = { CountedSource(summary: $0) }
        let shown = directory.store(for: Self.summary(0))
        let list = NSObject()
        shown.shown(by: list)
        let drafted = directory.store(for: Self.summary(1))
        drafted.returnedDraft = AgentChatStore.ReturnedDraft(text: "keep me", attachments: [], promptID: nil)
        for index in 2...200 { _ = directory.store(for: Self.summary(index)) }
        #expect(directory.existingStore(id: "tab0", macID: "mac") === shown)
        #expect(directory.existingStore(id: "tab1", macID: "mac") === drafted)
        #expect(directory.loadedStores.count == RecentChatCap.defaultLimit + 2)
        withExtendedLifetime(list) {}
    }
    #endif
}
