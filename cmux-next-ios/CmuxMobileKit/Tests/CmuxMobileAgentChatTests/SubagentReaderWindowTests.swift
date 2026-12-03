#if os(iOS)
@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
import UIKit

/// MEM-CAP for the subagent transcript (infinite lists I10, L7): a reader who scrolls up through a
/// 10,000-item subagent holds a window of rows around the one they read. Rows far below go to a
/// newer disk and come back as they scroll down; Jump to the end shows the newest rows at once and
/// moves the rest under the older disk in order; a live item and a replay of items on disk change
/// nothing.
@MainActor
@Suite(.serialized) struct SubagentReaderWindowTests {
    /// A finished (or running) subagent of `count` items whose older and newer rows spill to their
    /// own folder.
    static func windowed(_ count: Int, running: Bool = false) -> (AgentChatStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "subagent-reader-\(UUID().uuidString)")
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.makeSubagentSpill = { _ in RowSpill(directory: folder.appending(path: "older"), pageSize: SubagentWindow.pageRows, maxRows: 100_000) }
        store.makeSubagentNewerSpill = { _ in RowSpill(directory: folder.appending(path: "newer-\(UUID().uuidString)"), pageSize: SubagentWindow.pageRows, maxRows: 100_000) }
        store.apply(.subagent(AgentSubagentChange(id: "s", name: "Probe", task: "Check the transport", state: .running,
                                                  at: ChatTranscriptSourceTests.at)))
        for n in 0..<count { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        if !running { store.apply(.subagent(AgentSubagentChange(id: "s", state: .completed, at: ChatTranscriptSourceTests.at))) }
        return (store, folder)
    }

    static func rows(_ items: [TurnItem]) -> [String] {
        TurnRowBuilder.rows(items, hidden: [], permissionTools: TurnRowBuilder.permissionTools(items)).rows.map(\.id)
    }

    /// Rows held in memory (shown and the newest kept behind a window).
    static func held(_ store: AgentChatStore) -> Int { rows(store.subagent("s")?.items ?? []).count }

    static func shownRows(_ store: AgentChatStore) -> [String] { rows(store.subagentShown("s")?.items ?? []) }

    /// Every item, newest last: memory, older disk and newer disk add up to `count`.
    static func total(_ store: AgentChatStore) -> Int {
        (store.subagent("s")?.items.count ?? 0) + store.subagentItemsOnDisk("s") + store.subagentNewerItemsOnDisk("s")
    }

    /// The reader scrolls up from the end to the start, reading the row `ahead` rows below the top of
    /// what shows each time a page lands. Returns the most rows held.
    static func scrollToStart(_ store: AgentChatStore, ahead: Int = 10) async -> Int {
        var most = held(store)
        while store.subagentItemsOnDisk("s") > 0 {
            await store.loadEarlierSubagentItemsNow("s")
            let shown = shownRows(store)
            store.keepSubagentWindow("s", reading: shown[min(ahead, shown.count - 1)])
            most = max(most, held(store))
        }
        return most
    }

    @Test func scrollingUpTenThousandItemsHoldsTheCapAndReadsEveryRowInOrder() async throws {
        let (store, folder) = Self.windowed(10_000)
        defer { try? FileManager.default.removeItem(at: folder) }
        let expected = SubagentWindowTests.shape(ListWorkCountersTests.longStore(10_000, running: false).subagent("s")?.items ?? [])
        try #require(expected.count == 10_000)
        #expect(store.subagentItemsOnDisk("s") > 9000, "the start went to disk")

        let up = await Self.scrollToStart(store)
        #expect(up <= AgentChatStore.subagentRowsCap, "scrolling up held \(up) rows (cap \(AgentChatStore.subagentRowsCap))")
        #expect(Self.total(store) == 10_000)
        let start = try #require(store.subagentShown("s")).items
        #expect(SubagentWindowTests.shape(start) == Array(expected.prefix(start.count)), "the start shows whole and in order")

        // Back down: every item comes back once, in order, and the window stays within the cap.
        var read = start
        var most = Self.held(store)
        var steps = 0
        while !store.subagentShowsNewest("s"), steps < 2000 {
            steps += 1
            await store.loadNewerSubagentItemsNow("s")
            let shown = try #require(store.subagentShown("s")).items
            let known = Set(read.map(\.id))
            read += shown.filter { !known.contains($0.id) }
            let rows = Self.shownRows(store)
            store.keepSubagentWindow("s", reading: rows[max(0, rows.count - 10)])
            most = max(most, Self.held(store))
        }
        let rest = try #require(store.subagent("s")).items
        let known = Set(read.map(\.id))
        read += rest.filter { !known.contains($0.id) }
        #expect(store.subagentShowsNewest("s"), "the newest rows show again")
        #expect(most <= AgentChatStore.subagentRowsCap, "scrolling down held \(most) rows")
        Attachment.record("MEMCAP subagent items=10000 heldUp=\(up) heldDown=\(most) cap=\(AgentChatStore.subagentRowsCap)", named: "memcap-subagent.txt")
        #expect(SubagentWindowTests.shape(read) == expected, "scrolling down read \(read.count) items, not every item once in order")
    }

    @Test func jumpToTheEndShowsTheNewestRowsAndTheOlderDiskKeepsTheOrder() async throws {
        let (store, folder) = Self.windowed(3000)
        defer { try? FileManager.default.removeItem(at: folder) }
        let expected = SubagentWindowTests.shape(ListWorkCountersTests.longStore(3000, running: false).subagent("s")?.items ?? [])
        // Halfway up, the reader's window hides the end.
        while store.subagentItemsOnDisk("s") > 1500 {
            await store.loadEarlierSubagentItemsNow("s")
            let shown = Self.shownRows(store)
            store.keepSubagentWindow("s", reading: shown[min(10, shown.count - 1)])
        }
        try #require(!store.subagentShowsNewest("s"))
        try #require(store.subagentNewerItemsOnDisk("s") > 0)
        await store.showNewestSubagentItemsNow("s")
        #expect(store.subagentShowsNewest("s"))
        #expect(store.subagentNewerItemsOnDisk("s") == 0, "the newer disk moved under the older one")
        let newest = SubagentWindowTests.shape(try #require(store.subagent("s")).items)
        #expect(newest == Array(expected.suffix(newest.count)), "the newest items show")
        #expect(newest.count <= SubagentWindow.limit)
        #expect(Self.total(store) == 3000)
        // Scrolling up from the end reads the items before the newest in order.
        for _ in 0..<5 { await store.loadEarlierSubagentItemsNow("s") }
        let back = SubagentWindowTests.shape(try #require(store.subagent("s")).items)
        #expect(back == Array(expected.suffix(back.count)), "older pages after the jump come back in order")
    }

    /// Scrolls up until at most `onDisk` items wait on the older disk.
    static func scrollUp(_ store: AgentChatStore, toOnDisk onDisk: Int) async {
        while store.subagentItemsOnDisk("s") > onDisk {
            await store.loadEarlierSubagentItemsNow("s")
            let shown = shownRows(store)
            store.keepSubagentWindow("s", reading: shown[min(10, shown.count - 1)])
        }
    }

    /// Every item, read back from the top after a jump.
    static func readAll(_ store: AgentChatStore) async -> [String] {
        while store.subagentItemsOnDisk("s") > 0 { await store.loadEarlierSubagentItemsNow("s") }
        return SubagentWindowTests.shape(store.subagent("s")?.items ?? [])
    }

    @Test func jumpToTheEndDuringANewerPageLoadReadsEveryItemOnce() async throws {
        // Review of #73492: a newer page on its way and the jump's move both popped the newer disk.
        let (store, folder) = Self.windowed(3000)
        defer { try? FileManager.default.removeItem(at: folder) }
        await Self.scrollUp(store, toOnDisk: 1500)
        try #require(store.subagentNewerItemsOnDisk("s") > 0)
        // The list asks for newer pages while the jump waits for the one on its way: every load
        // that starts before the jump moves the newer disk must land first.
        store.loadNewerSubagentItems("s")
        let jump = Task { @MainActor in await store.showNewestSubagentItems("s") }
        for _ in 0 ..< 200 where !store.subagentShowsNewest("s") {
            await Task.yield()
            store.loadNewerSubagentItems("s")
        }
        #expect(await jump.value)
        await store.showNewestSubagentItemsNow("s")
        #expect(store.subagentShowsNewest("s"))
        #expect(store.subagentNewerItemsOnDisk("s") == 0)
        #expect(Self.total(store) == 3000)
        #expect(await Self.readAll(store) == SubagentWindowTests.expected(3000), "an item went missing, came back twice or out of order")
    }

    @Test func aSubagentRunningBehindTheWindowHoldsTheCapAndReadsInOrder() async throws {
        // Review of #73492: items streamed while a reader read far above grew the newest rows
        // behind the window without bound.
        let (store, folder) = Self.windowed(1000, running: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        await Self.scrollUp(store, toOnDisk: 400)
        try #require(!store.subagentShowsNewest("s"))
        var most = Self.held(store)
        for n in 1000..<4000 {
            store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n)))
            if n % 50 == 0 { most = max(most, Self.held(store)) }
        }
        most = max(most, Self.held(store))
        #expect(most <= AgentChatStore.subagentRowsCap, "streaming behind the window held \(most) rows (cap \(AgentChatStore.subagentRowsCap))")
        #expect(Self.total(store) == 4000)
        let expected = SubagentWindowTests.expected(4000)
        // Scrolling down reads every item below the window once, in order, within the cap.
        var read = try #require(store.subagentShown("s")).items
        var steps = 0
        while !store.subagentShowsNewest("s"), steps < 2000 {
            steps += 1
            await store.loadNewerSubagentItemsNow("s")
            let known = Set(read.map(\.id))
            read += try #require(store.subagentShown("s")).items.filter { !known.contains($0.id) }
            let rows = Self.shownRows(store)
            store.keepSubagentWindow("s", reading: rows[max(0, rows.count - 10)])
            most = max(most, Self.held(store))
        }
        #expect(store.subagentShowsNewest("s"))
        #expect(most <= AgentChatStore.subagentRowsCap, "scrolling down held \(most) rows")
        let shape = SubagentWindowTests.shape(read)
        #expect(shape == Array(expected.suffix(shape.count)), "scrolling down read \(shape.count) items out of order or lost one")
        // A jump after more arrivals keeps every item once.
        await Self.scrollUp(store, toOnDisk: 2000)
        for n in 4000..<4500 { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        await store.showNewestSubagentItemsNow("s")
        #expect(Self.total(store) == 4500)
        #expect(await Self.readAll(store) == SubagentWindowTests.expected(4500), "an item went missing after the jump")
    }

    @Test func aRunningCallBehindTheWindowKeepsItsUpdatesAndTheCapHoldsOnceItEnds() async throws {
        let (store, folder) = Self.windowed(1000, running: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        await Self.scrollUp(store, toOnDisk: 400)
        try #require(!store.subagentShowsNewest("s"))
        let live = ACPToolCall(id: "live", title: "Run tests", kind: .execute, status: .inProgress)
        store.apply(.subagentUpdate(subagentID: "s", .toolCall(live)))
        for n in 1000..<2000 { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        #expect(store.subagent("s")?.items.contains { $0.id == "c-live" } == true, "the running call went to disk")
        store.apply(.subagentUpdate(subagentID: "s", .toolCallUpdate(ACPToolCallUpdate(toolCallId: "live", status: .completed))))
        for n in 2000..<2100 { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        #expect(Self.held(store) <= AgentChatStore.subagentRowsCap, "held \(Self.held(store)) rows once the call ended")
        #expect(Self.total(store) == 2101)
        // Wherever it went once done, the call took its update, once.
        await store.showNewestSubagentItemsNow("s")
        while store.subagentItemsOnDisk("s") > 0 { await store.loadEarlierSubagentItemsNow("s") }
        let calls = try #require(store.subagent("s")).items.filter { $0.id == "c-live" }
        #expect(calls.count == 1, "the call is in the subagent once")
        if case .tool(let call) = calls.first { #expect(!call.isRunning, "the call took its update") }
    }

    @Test func aLiveItemBelowTheReaderStaysInMemoryAndTakesItsUpdate() async throws {
        let (store, folder) = Self.windowed(1500, running: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A tool item's id is "c-" and its call's.
        let live = ACPToolCall(id: "live", title: "Run tests", kind: .execute, status: .inProgress)
        store.apply(.subagentUpdate(subagentID: "s", .toolCall(live)))
        for n in 1500..<1700 { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        _ = await Self.scrollToStart(store)
        let items = try #require(store.subagent("s")).items
        #expect(items.contains { $0.id == "c-live" }, "the running call went to disk")
        store.apply(.subagentUpdate(subagentID: "s", .toolCallUpdate(ACPToolCallUpdate(toolCallId: "live", status: .completed))))
        // Done, the call is no longer live: it may go to the newer disk with the rows around it.
        #expect(Self.total(store) == 1701)
        await store.showNewestSubagentItemsNow("s")
        while store.subagentItemsOnDisk("s") > 0 { await store.loadEarlierSubagentItemsNow("s") }
        let calls = try #require(store.subagent("s")).items.filter { $0.id == "c-live" }
        #expect(calls.count == 1, "the call is in the subagent once")
        if case .tool(let call) = calls.first { #expect(!call.isRunning, "the update found the call in memory") }
    }

    @Test func aReplayOfItemsOnTheNewerDiskAddsNothing() async throws {
        let (store, folder) = Self.windowed(2000)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = await Self.scrollToStart(store)
        try #require(store.subagentNewerItemsOnDisk("s") > 0)
        let before = Self.total(store)
        let memory = try #require(store.subagent("s")).items.count
        // Items 600..<1200 are on the newer disk now; the chat's log replays them.
        for n in 600..<1200 where n % 5 >= 2 { store.apply(.subagentUpdate(subagentID: "s", SubagentWindowTests.item(n))) }
        #expect(Self.total(store) == before, "a replayed item was added again")
        #expect(try #require(store.subagent("s")).items.count == memory)
    }
}
#endif
