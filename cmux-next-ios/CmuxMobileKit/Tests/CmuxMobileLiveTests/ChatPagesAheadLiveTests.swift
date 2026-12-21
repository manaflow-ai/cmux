import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The read-ahead of older pages through the real hub and chat source, against a fake acpmux:
/// a Mac that says `logStamp` has the open chat's whole history read to disk with nobody
/// scrolling, and scrolling up then asks the Mac nothing; a Mac from before `logStamp` is read
/// exactly as it was.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct ChatPagesAheadLiveTests {
    typealias Open = ChatOpenSnapshotLiveTests

    static let summary = AgentSessionSummary(id: "tab1", name: "Fix", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                             workspaceTitle: "w", macName: "mini", macID: "mac1", accountID: "acct")
    nonisolated static let turns = 40

    /// A fake acpmux with `turns` finished turns (5 records each): the attach answers the newest
    /// two, each `_acpmux/events` the two turns before `beforeSeq`. `asks` gets each `beforeSeq`.
    nonisolated static func fakeAcpmux(asks: Open.Attaches, stamp: Int?, newest: Int = 2) -> MockMacLink {
        let said = stamp.map { #","logStamp":\#($0)"# } ?? ""
        return MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                // A reattach (`afterSeq`): nothing ran while the link was down.
                if ((object["params"] as? [String: Any])?["afterSeq"] as? NSNumber)?.intValue ?? 0 > 0 {
                    return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"events":[]\#(said)}"#)]
                }
                let page = ((turns - newest) ..< turns).flatMap(Open.turnRecords).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":true,"events":[\#(page)]\#(said)}"#)]
            case "_acpmux/events":
                let params = object["params"] as? [String: Any]
                let before = (params?["beforeSeq"] as? NSNumber)?.intValue ?? 0
                asks.append(before)
                // Turn n holds seqs n*5+1 ... n*5+5: the turns wholly before `before`.
                let top = max(0, (before - 1) / 5)
                let from = max(0, top - 2)
                let page = (from ..< top).flatMap(Open.turnRecords).joined(separator: ",")
                return [reply(#"{"hasMore":\#(from > 0),"createdAt":1,"events":[\#(page)]\#(said)}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "pages-ahead-live-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// The next older page a reader is shown: its turns, and whether more are above it.
    nonisolated static func nextOlderPage(_ events: inout AsyncStream<AgentSessionEvent>.AsyncIterator) async -> (turns: [String], hasEarlier: Bool)? {
        while let event = await events.next() {
            if case .earlierPage(let page, let hasEarlier) = event { return (Open.userMessages(page), hasEarlier) }
        }
        return nil
    }

    static func opened(_ link: MockMacLink, cache: AgentChatPageCache) async throws -> (AcpmuxHub, AcpmuxSessionSource) {
        let hub = AcpmuxHub()
        hub.pageCache = cache
        hub.prefetchDevice = { (false, false) }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        return (hub, hub.source(sessionID: "s1", summary: summary))
    }

    @Test func theOpenChatsWholeHistoryIsReadToDiskAndScrollingUpAsksTheMacNothing() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let asks = Open.Attaches()
        let (hub, source) = try await Self.opened(Self.fakeAcpmux(asks: asks, stamp: 0), cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        guard case .batch = try #require(await events.next()) else {
            Issue.record("the chat did not open on its newest page")
            return
        }
        // Nobody scrolls: the pages come, the newest older one first, down to the chat's start.
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
        let anchor = (Self.turns - 2) * 5 + 1
        let every = Array(stride(from: anchor, through: 11, by: -10))
        await Open.waitUntil { asks.all.count >= every.count }
        #expect(asks.all == every)
        var whole = false
        let waitDeadline94 = ContinuousClock.now + .seconds(60)
        while !whole, ContinuousClock.now < waitDeadline94 {
            whole = await cache.next(key, version: version, from: anchor) == .whole
            if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
        }
        if !whole { Issue.record("timed out after 60 s waiting for: !whole") }

        // The reader scrolls up to the chat's start: every page comes off disk.
        var shown: [String] = []
        var hasEarlier = true
        while hasEarlier {
            source.loadEarlierHistory()
            let page = try #require(await Self.nextOlderPage(&events))
            shown.insert(contentsOf: page.turns, at: 0)
            hasEarlier = page.hasEarlier
        }
        #expect(shown == (0 ..< Self.turns - 2).map { "t\($0)" })
        #expect(asks.all == every, "scrolling up asked the Mac for nothing")
    }

    /// History that arrives after a move (acpmux `adopt_history`) rewrites the log under the pages
    /// kept: its notice reaches the open chat live, and from then no kept page is shown. The
    /// reader's next older page is read from the Mac, until the next attach says the log's stamp.
    @Test func historyThatArrivesAfterAMoveIsNeverReadFromThePagesKeptBeforeIt() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let asks = Open.Attaches()
        let (hub, source) = try await Self.opened(Self.fakeAcpmux(asks: asks, stamp: 0), cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        guard case .batch = try #require(await events.next()) else {
            Issue.record("the chat did not open on its newest page")
            return
        }
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
        let anchor = (Self.turns - 2) * 5 + 1
        var whole = false
        let waitDeadline131 = ContinuousClock.now + .seconds(60)
        while !whole, ContinuousClock.now < waitDeadline131 {
            whole = await cache.next(key, version: version, from: anchor) == .whole
            if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
        }
        if !whole { Issue.record("timed out after 60 s waiting for: !whole") }
        let askedAhead = asks.all.count

        let notice = #"{"sessionId":"s1","seq":\#(Self.turns * 5 + 1),"at":9,"dir":"mux","kind":"host_notice","msg":{"text":"Earlier history arrived.","source":"move"}}"#
        source.receive(record: try #require(JSONValue(jsonData: Data(notice.utf8))))

        source.loadEarlierHistory()
        let page = try #require(await Self.nextOlderPage(&events))
        #expect(page.turns == ["t36", "t37"])
        #expect(asks.all.count > askedAhead, "the page came from the Mac, not from the pages kept before the move")
        #expect(asks.all.dropFirst(askedAhead).first == anchor)
        // And they are gone from this phone: a relaunch with no link shows none of them.
        var kept = await cache.bytesOnDisk()
        let waitDeadline147 = ContinuousClock.now + .seconds(60)
        while kept > 0, ContinuousClock.now < waitDeadline147 {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls the disk; the suite's time limit bounds it
            kept = await cache.bytesOnDisk()
        }
        if kept > 0 { Issue.record("timed out after 60 s waiting for: kept > 0") }
        #expect(await cache.keptVersion(key, sessionID: "s1", shapes: AcpmuxSessionSource.pagesShapes) == nil)
    }

    /// The batch a reader starts from (the attach's page, or the turns this phone kept).
    nonisolated static func firstBatch(_ events: inout AsyncStream<AgentSessionEvent>.AsyncIterator) async -> [AgentSessionEvent]? {
        while let event = await events.next() {
            if case .batch(let batch) = event { return batch }
        }
        return nil
    }

    /// Waits until every page before `anchor` is on disk.
    static func whole(_ cache: AgentChatPageCache, _ key: String, _ version: ChatPagesVersion, below anchor: Int) async {
        var whole = false
        let waitDeadline165 = ContinuousClock.now + .seconds(60)
        while !whole, ContinuousClock.now < waitDeadline165 {
            whole = await cache.next(key, version: version, from: anchor) == .whole
            if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
        }
        if !whole { Issue.record("timed out after 60 s waiting for: !whole") }
    }

    /// Scrolls up until the chat's start, or until `empties` asks in a row showed nothing: the
    /// turns shown, oldest first, and whether the chat still says older ones exist.
    nonisolated static func scrollUp(_ source: AcpmuxSessionSource, _ events: inout AsyncStream<AgentSessionEvent>.AsyncIterator,
                                     empties: Int = 200) async -> (shown: [String], hasEarlier: Bool) {
        var shown: [String] = []
        var hasEarlier = true
        var empty = 0
        while hasEarlier, empty < empties {
            await source.loadEarlierHistory()
            guard let page = await nextOlderPage(&events) else { break }
            shown.insert(contentsOf: page.turns, at: 0)
            hasEarlier = page.hasEarlier
            if page.turns.isEmpty {
                empty += 1
                try? await Task.sleep(for: .milliseconds(5)) // test: a page not here yet (the kept copy still loading)
            } else {
                empty = 0
            }
        }
        return (shown, hasEarlier)
    }

    /// The link drops with every older page on disk (Aziz's Mac asleep, a tunnel): scrolling up
    /// shows them all, in order, with nothing asked of the Mac. It used to show nothing: an older
    /// read ended at once while the link was down, before the disk was looked at (verdict V2,
    /// 2026-12-13: "Loading" for as long as the link stayed down, 3.2 MB of the chat on disk).
    @Test func withTheLinkDownOlderPagesComeOffDiskInOrder() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let asks = Open.Attaches()
        let (hub, source) = try await Self.opened(Self.fakeAcpmux(asks: asks, stamp: 0), cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        guard case .batch = try #require(await events.next()) else {
            Issue.record("the chat did not open on its newest page")
            return
        }
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
        await Self.whole(cache, key, version, below: (Self.turns - 2) * 5 + 1)
        let asked = asks.all

        await hub.bind(nil)
        #expect(!hub.isReady)
        let up = await Self.scrollUp(source, &events, empties: 3)
        #expect(up.shown == (0 ..< Self.turns - 2).map { "t\($0)" }, "every older turn, once, oldest first")
        #expect(!up.hasEarlier, "the chat's start was reached")
        #expect(asks.all == asked, "nothing was asked of the Mac")
    }

    /// A chat reopened with no link (a relaunch offline, the Mac asleep) says the link is down,
    /// the same line a chat says when its link drops while it is open: "Connecting to {Mac}…".
    /// It said "Updating…" with a spinner for as long as the link stayed down (verdict V2b,
    /// 2026-12-13): a source made with no link never said the link was down, so the chat read
    /// its wait for history as a read in flight. When the link is back the line goes.
    @Test func aChatReopenedWithNoLinkSaysItIsConnectingNotUpdating() async throws {
        let directory = Self.folder(), keptFolder = Self.folder()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: keptFolder)
        }
        let newest = 30
        do {
            let transcripts = AgentTranscriptCache(directory: keptFolder, writeDelay: .milliseconds(0))
            let hub = AcpmuxHub()
            hub.transcriptCache = transcripts
            hub.pageCache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
            hub.prefetchDevice = { (false, false) }
            let link = Self.fakeAcpmux(asks: Open.Attaches(), stamp: 0, newest: newest)
            await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
            let source = hub.source(sessionID: "s1", summary: Self.summary)
            defer { withExtendedLifetime((hub, source)) {} }
            var events = source.events().makeAsyncIterator()
            _ = await events.next()
            await hub.bind(nil)
            transcripts.flush()
        }

        let hub = AcpmuxHub()
        hub.transcriptCache = AgentTranscriptCache(directory: keptFolder, writeDelay: .milliseconds(0))
        hub.pageCache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        hub.prefetchDevice = { (false, false) }
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source, quietStatus: QuietStatusGate(delay: .zero), linkGrace: QuietStatusGate(delay: .zero))
        defer { withExtendedLifetime((hub, source, store)) {} }
        await Self.until { store.hasTurns && store.connectionLine != nil }
        #expect(store.hasTurns, "the reopened chat shows the turns this phone kept")
        #expect(store.summary.status == .disconnected, "the chat knows it has no link")
        #expect(store.connectionLine == "Connecting to \(Self.summary.macName)…", "it says the link is down, not Updating…")

        let link = Self.fakeAcpmux(asks: Open.Attaches(), stamp: 0, newest: newest)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await Self.until { store.connectionLine == nil }
        #expect(store.connectionLine == nil, "with the link back and the chat caught up it says nothing")
        #expect(store.summary.status != .disconnected)
    }

    /// Waits on the clock until `done`, at most 10 s.
    static func until(_ done: () -> Bool) async {
        for _ in 0 ..< 2000 where !done() {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls a state the chat's own tasks set; bounded
        }
    }

    /// A relaunch with no link at all: the chat opens on the turns this phone kept, and scrolling
    /// up goes on through the rest of the kept copy and then the pages on disk, down to the
    /// chat's start, in order. The kept copy is larger than what a reopened chat first shows
    /// (`AgentTranscriptCache.firstScreenRecords`), so the turns between the two come from it.
    @Test func aRelaunchWithNoLinkScrollsUpThroughTheKeptCopyAndThePagesOnDisk() async throws {
        let directory = Self.folder(), keptFolder = Self.folder()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: keptFolder)
        }
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        // The open reads the newest 30 turns (150 records): more than a reopened chat's first frame.
        let newest = 30
        do {
            let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
            let transcripts = AgentTranscriptCache(directory: keptFolder, writeDelay: .milliseconds(0))
            let hub = AcpmuxHub()
            hub.transcriptCache = transcripts
            hub.pageCache = cache
            hub.prefetchDevice = { (false, false) }
            let link = Self.fakeAcpmux(asks: Open.Attaches(), stamp: 0, newest: newest)
            await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
            let source = hub.source(sessionID: "s1", summary: Self.summary)
            defer { withExtendedLifetime((hub, source)) {} }
            var events = source.events().makeAsyncIterator()
            _ = await events.next()
            let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
            await Self.whole(cache, key, version, below: (Self.turns - newest) * 5 + 1)
            await hub.bind(nil)
            transcripts.flush()
        }

        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let hub = AcpmuxHub()
        hub.transcriptCache = AgentTranscriptCache(directory: keptFolder, writeDelay: .milliseconds(0))
        hub.pageCache = cache
        hub.prefetchDevice = { (false, false) }
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        let first = try #require(await Self.firstBatch(&events), "the reopened chat opens on the turns this phone kept")
        let opened = Open.userMessages(first)
        let oldestShown = try #require(opened.first.flatMap { Int($0.dropFirst()) })
        #expect(oldestShown > Self.turns - newest, "the first frame holds fewer turns than the kept copy")
        #expect(opened == (oldestShown ..< Self.turns).map { "t\($0)" })

        let up = await Self.scrollUp(source, &events)
        #expect(up.shown == (0 ..< oldestShown).map { "t\($0)" }, "every older turn, once, oldest first")
        #expect(!up.hasEarlier, "the chat's start was reached")
    }

    /// The link is down and the page is not on this phone: the ask ends with nothing shown and
    /// older turns still promised (the chat's waiting state, not a read that never ends), and the
    /// page comes by itself when the link is back.
    @Test func aPageThatIsNotOnThisPhoneWaitsForTheLinkAndComesWhenItIsBack() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A phone below its free floor keeps no page.
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in 0 })
        let asks = Open.Attaches()
        let link = Self.fakeAcpmux(asks: asks, stamp: 0)
        let (hub, source) = try await Self.opened(link, cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        guard case .batch = try #require(await events.next()) else {
            Issue.record("the chat did not open on its newest page")
            return
        }
        await hub.bind(nil)
        source.loadEarlierHistory()
        let waiting = try #require(await Self.nextOlderPage(&events))
        #expect(waiting.turns.isEmpty)
        #expect(waiting.hasEarlier, "older turns are still promised")
        #expect(asks.all.isEmpty)
        #expect(await cache.bytesOnDisk() == 0)

        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let page = try #require(await Self.nextOlderPage(&events))
        #expect(page.turns == ["t36", "t37"], "the page the reader waited for came when the link was back")
        #expect(asks.all.first == (Self.turns - 2) * 5 + 1)
    }

    /// A relaunch (a new hub and source on the same folder): nothing on disk is read again.
    @Test func aRelaunchReadsNothingAgain() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        let anchor = (Self.turns - 2) * 5 + 1
        for run in 0 ..< 2 {
            let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
            let asks = Open.Attaches()
            let (hub, source) = try await Self.opened(Self.fakeAcpmux(asks: asks, stamp: 0), cache: cache)
            defer { withExtendedLifetime((hub, source)) {} }
            var events = source.events().makeAsyncIterator()
            _ = await events.next()
            let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
            if run == 0 {
                await Open.waitUntil { asks.all.count >= 19 }
                var whole = false
                let waitDeadline375 = ContinuousClock.now + .seconds(60)
                while !whole, ContinuousClock.now < waitDeadline375 {
                    whole = await cache.next(key, version: version, from: anchor) == .whole
                    if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
                }
                if !whole { Issue.record("timed out after 60 s waiting for: !whole") }
            } else {
                source.loadEarlierHistory()
                let page = try #require(await Self.nextOlderPage(&events))
                #expect(page.turns == ["t36", "t37"])
                #expect(asks.all.isEmpty, "the second run asked the Mac for no page")
            }
        }
    }

    /// A Mac from before `logStamp`: no page is read ahead and none is kept; a scroll up reads the
    /// page before the chat and one ahead of it, as it always did.
    @Test func anOlderMacIsReadAsItWas() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let asks = Open.Attaches()
        let (hub, source) = try await Self.opened(Self.fakeAcpmux(asks: asks, stamp: nil), cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = await events.next()
        source.loadEarlierHistory()
        let page = try #require(await Self.nextOlderPage(&events))
        #expect(page.turns == ["t36", "t37"])
        await Open.waitUntil { asks.all.count >= 2 }
        #expect(asks.all == [191, 181], "the reader's page and the one read ahead of it, nothing more")
        #expect(await cache.bytesOnDisk() == 0)
    }
}
