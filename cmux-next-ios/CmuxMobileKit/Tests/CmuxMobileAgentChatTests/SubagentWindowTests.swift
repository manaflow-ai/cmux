#if os(iOS)
@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
import UIKit

/// Gap 8 (infinite lists, chats lane; paging design §10, L7): a subagent kept every item it ever
/// streamed in memory for the session, 2000 items and more. Its transcript is now a window over the
/// newest items: past ``SubagentWindow/limit`` the oldest rows go to disk, scrolling up brings them
/// back a page at a time without moving the row being read, and back at the end they go again.
@MainActor
@Suite(.serialized) struct SubagentWindowTests {
    /// A 2000-item subagent whose window spills to its own folder.
    static func windowed(_ count: Int = 2000, running: Bool) -> (AgentChatStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "subagent-window-\(UUID().uuidString)")
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.makeSubagentSpill = { _ in RowSpill(directory: folder, pageSize: SubagentWindow.pageRows, maxRows: 100_000) }
        store.apply(.subagent(AgentSubagentChange(id: "s", name: "Probe", task: "Check the transport", state: .running,
                                                  at: ChatTranscriptSourceTests.at)))
        for n in 0..<count { store.apply(.subagentUpdate(subagentID: "s", Self.item(n))) }
        if !running { store.apply(.subagent(AgentSubagentChange(id: "s", state: .completed, at: ChatTranscriptSourceTests.at))) }
        return (store, folder)
    }

    /// `ListWorkCountersTests.longStore`'s items: answers, thoughts and runs of three tool calls.
    static func item(_ n: Int) -> ACPSessionUpdate {
        switch n % 5 {
        case 0: .agentMessageChunk(text: "Answer \(n): the dialer retries.", messageId: "m\(n)")
        case 1: .agentThoughtChunk(text: "Thinking \(n)")
        default: .toolCall(ACPToolCall(id: "c\(n)", title: "Read f\(n).swift", kind: .read, status: .completed))
        }
    }

    /// The items' ids in order, a thought's (a fresh id each run) as "t".
    static func shape(_ items: [TurnItem]) -> [String] {
        items.map { item in
            if case .thought = item { return "t" }
            return item.id
        }
    }

    static func expected(_ count: Int) -> [String] {
        let whole = ListWorkCountersTests.longStore(count, running: false)
        return shape(whole.subagent("s")?.items ?? [])
    }

    static func open(_ store: AgentChatStore) async -> (SubagentTranscriptHost, UIWindow) {
        let host = SubagentTranscriptHost(store: store, subagentID: "s")
        host.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.isHidden = false
        for _ in 0..<120 where !host.positioned { await ListWorkCountersTests.frame(window) }
        for _ in 0..<10 { await ListWorkCountersTests.frame(window) }
        return (host, window)
    }

    @Test func aStreamingSubagentKeepsAtMostItsWindowInMemory() throws {
        let (store, folder) = Self.windowed(running: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let agent = try #require(store.subagent("s"))
        #expect(agent.items.count <= SubagentWindow.limit, "\(agent.items.count) items in memory for a 2000-item subagent")
        #expect(agent.items.count >= SubagentWindow.keep, "the window keeps its newest \(SubagentWindow.keep)")
        let onDisk = store.subagentItemsOnDisk("s")
        #expect(onDisk + agent.items.count == 2000, "\(onDisk) on disk and \(agent.items.count) in memory, of 2000")
        #expect(Self.shape(agent.items) == Array(Self.expected(2000).suffix(agent.items.count)), "memory holds the newest items, in order")
    }

    /// The transcript's older edge in PagedList's terms (the seam a `.up` PagedList reads): `.more`
    /// while items wait on disk, `.loading` while a page is on its way back, `.end` once the first
    /// item is in memory.
    @Test func theOlderEdgeSaysWhatWaitsOnDisk() async throws {
        let (store, folder) = Self.windowed(running: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = ChatTranscriptSource.subagent("s", store: store)
        let earlier = try #require(source.earlier)
        #expect(earlier.edge() == .more, "older items are on disk")
        var pages = 0
        while store.subagentItemsOnDisk("s") > 0, pages < 100 {
            await store.loadEarlierSubagentItemsNow("s")
            pages += 1
        }
        #expect(store.subagentItemsOnDisk("s") == 0, "every page came back")
        #expect(earlier.edge() == .end, "the first item is in memory")
        #expect(Self.shape(store.subagent("s")?.items ?? []) == Self.expected(2000), "every item back, in order")
        let small = ChatTranscriptSource.subagent("none", store: store)
        #expect(small.earlier?.edge() == .end, "a subagent with nothing on disk has no older page")
    }

    /// A page of earlier history is built in a store of its own and moved in: a subagent past the
    /// window in that page keeps every item (a window there spilled into a folder that went with
    /// that store).
    @Test func aHistoryPageKeepsEverySubagentItem() throws {
        let at = ChatTranscriptSourceTests.at
        let store = AgentChatStore(source: PagingSource())
        store.nextFrame = nil
        store.apply(.userMessage(text: "newest", promptId: "p2", turnId: "t2", attachments: [], at: at))
        var events: [AgentSessionEvent] = [.userMessage(text: "older", promptId: "p1", turnId: "t1", attachments: [], at: at),
                                           .subagent(AgentSubagentChange(id: "old", name: "Old", task: "task", state: .completed, at: at))]
        events += (0..<500).map { .subagentUpdate(subagentID: "old", Self.item($0)) }
        events.append(.turnResult(turnId: "t1", status: .completed, errorText: nil, at: at))
        store.apply(.earlierPage(events, hasEarlier: false))
        let agent = try #require(store.subagent("old"), "the page's subagent came in")
        let onDisk = store.subagentItemsOnDisk("old")
        #expect(agent.items.count + onDisk == 500, "\(agent.items.count) in memory, \(onDisk) on disk, of 500")
    }

    final class PagingSource: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    @Test func aRunOfCallsIsNeverSplitAndARunningCallStays() {
        // A run of calls is one row: the window cuts at a row's start.
        let items: [TurnItem] = (0..<10).map { .tool(ACPToolCall(id: "c\($0)", title: "Read", kind: .read, status: .completed)) }
            + [.message(id: "m", markdown: "done")]
        #expect(SubagentWindow.cut(items, keeping: 1) == 10, "the ten calls go together, the answer stays")
        #expect(SubagentWindow.rows(items, cut: 10).map(\.count) == [10], "one row on disk")
        #expect(SubagentWindow.cut(items, keeping: 3) == 0, "the run stays whole rather than leave fewer than kept")
        // A running call, and everything after it, stays in memory.
        var live = (0..<6).map { TurnItem.message(id: "m\($0)", markdown: "a") }
        live.insert(.tool(ACPToolCall(id: "run", title: "Build", kind: .execute, status: .inProgress)), at: 2)
        #expect(SubagentWindow.cut(live, keeping: 1) == 2)
    }

    @Test func olderItemsComeBackOnScrollUpAndTheReaderNeverMoves() async throws {
        let (store, folder) = Self.windowed(running: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(store.subagentItemsOnDisk("s") > 0, "older items went to disk")
        let (host, window) = await Self.open(store)
        defer { window.isHidden = true }
        let view = host.list.collectionView
        #expect(host.list.layout.top(of: "subagent-of") == nil, "no parent pill while the start is on disk")
        let bottom = view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
        #expect(bottom - view.contentOffset.y < view.bounds.height, "a subagent whose start is on disk opens on its end")
        // The reader scrolls up to the top of what is shown, again and again, until the start shows.
        host.scrollViewWillBeginDragging(view)
        var landings = 0
        var worst: CGFloat = 0
        let deadline = Date().addingTimeInterval(60)
        while store.subagentItemsOnDisk("s") > 0, Date() < deadline {
            // The page this scroll asks for comes off disk on another queue and lands on a later
            // main-actor turn: the row being read is taken now, before it can.
            view.contentOffset.y = -view.adjustedContentInset.top
            view.layoutIfNeeded()
            guard let read = host.list.layout.firstRow(below: view.contentOffset.y + view.adjustedContentInset.top) else {
                await ListWorkCountersTests.frame(window)
                continue
            }
            let start = read.top - view.contentOffset.y
            let before = store.subagentItemsOnDisk("s")
            for _ in 0..<30 where store.subagentItemsOnDisk("s") == before { await ListWorkCountersTests.frame(window) }
            guard store.subagentItemsOnDisk("s") != before else { continue }
            for _ in 0..<3 { await ListWorkCountersTests.frame(window) }
            landings += 1
            let top = try #require(host.list.layout.top(of: read.id), "the row being read stays in the list")
            worst = max(worst, abs(top - view.contentOffset.y - start))
        }
        let agent = try #require(store.subagent("s"))
        Attachment.record("\(landings) pages landed under the reader; the row being read moved at most \(worst) pt", named: "gap8-reader.txt")
        #expect(store.subagentItemsOnDisk("s") == 0, "every page came back (\(store.subagentItemsOnDisk("s")) items still on disk)")
        // The reader's window (L7): what shows is the subagent's start, in order; rows far below the
        // reader went to the newer disk, and the newest rows wait in memory behind them.
        let shown = try #require(store.subagentShown("s"))
        #expect(Self.shape(shown.items) == Array(Self.expected(2000).prefix(shown.items.count)), "the start came back whole and in order")
        #expect(agent.items.count + store.subagentNewerItemsOnDisk("s") == 2000, "every item is in memory or on the newer disk")
        #expect(landings >= 3, "pages landed under the reader: \(landings)")
        #expect(worst <= 0.5, "the row being read moved \(worst) pt when a page landed")
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
        #expect(host.list.layout.top(of: "subagent-of") != nil, "the start (its parent pill) shows once the oldest page is back")

        // Back at the end, the pages brought back go to disk again.
        host.jumpToEnd()
        for _ in 0..<20 { await ListWorkCountersTests.frame(window) }
        // The newer disk moves under the older one a page at a time.
        for _ in 0..<200 where store.subagentNewerItemsOnDisk("s") > 0 { await ListWorkCountersTests.frame(window) }
        #expect(store.subagentNewerItemsOnDisk("s") == 0, "the newer disk moved under the older one")
        let after = try #require(store.subagent("s"))
        #expect(after.items.count <= SubagentWindow.limit, "back at the end, \(after.items.count) items stay in memory")
        #expect(store.subagentItemsOnDisk("s") + after.items.count == 2000)
    }

    @Test func aReaderAwayFromTheEndHoldsTheWindow() async throws {
        let (store, folder) = Self.windowed(400, running: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (host, window) = await Self.open(store)
        defer { window.isHidden = true }
        let view = host.list.collectionView
        host.scrollViewWillBeginDragging(view)
        view.contentOffset.y = -view.adjustedContentInset.top
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
        let shownBefore = try #require(store.subagentShown("s")).items.map(\.id)
        let read = try #require(host.list.layout.firstRow(below: view.contentOffset.y + view.adjustedContentInset.top))
        let start = read.top - view.contentOffset.y
        // Rows stream in below a reader who reads the oldest rows shown: none of the rows around
        // them go to disk (only rows far below, to the newer disk, L7), and nothing they read moves.
        for n in 400..<600 { store.apply(.subagentUpdate(subagentID: "s", Self.item(n))) }
        for _ in 0..<5 { await ListWorkCountersTests.frame(window) }
        let shownAfter = try #require(store.subagentShown("s")).items.map(\.id)
        let kept = min(shownBefore.count, 60)
        #expect(Array(shownAfter.prefix(kept)) == Array(shownBefore.prefix(kept)), "a row under the reader went to disk")
        let top = try #require(host.list.layout.top(of: read.id), "the row being read stays in the list")
        #expect(abs(top - view.contentOffset.y - start) <= 0.5, "rows that streamed in below moved the reader \(top - view.contentOffset.y - start) pt")
        let streamed = try #require(store.subagent("s")).items.count
        #expect(streamed + store.subagentItemsOnDisk("s") + store.subagentNewerItemsOnDisk("s") == 600, "every streamed item is kept")
        // Back on the end, the window trims again.
        host.jumpToEnd()
        for _ in 0..<20 { await ListWorkCountersTests.frame(window) }
        let trimmed = try #require(store.subagent("s")).items.count
        #expect(trimmed <= SubagentWindow.limit, "back on the end \(trimmed) items stay in memory")
    }
}
#endif
