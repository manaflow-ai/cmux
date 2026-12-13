import CmuxMobileAgentChat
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
    nonisolated static func fakeAcpmux(asks: Open.Attaches, stamp: Int?) -> MockMacLink {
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
                let newest = ((turns - 2) ..< turns).flatMap(Open.turnRecords).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":true,"events":[\#(newest)]\#(said)}"#)]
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
    static func nextOlderPage(_ events: inout AsyncStream<AgentSessionEvent>.AsyncIterator) async -> (turns: [String], hasEarlier: Bool)? {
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
        while !whole {
            whole = await cache.next(key, version: version, from: anchor) == .whole
            if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
        }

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
        while !whole {
            whole = await cache.next(key, version: version, from: anchor) == .whole
            if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
        }
        let askedAhead = asks.all.count

        let notice = #"{"sessionId":"s1","seq":\#(Self.turns * 5 + 1),"at":9,"dir":"mux","kind":"host_notice","msg":{"text":"Earlier history arrived.","source":"move"}}"#
        source.receive(record: try #require(JSONValue(jsonData: Data(notice.utf8))))

        source.loadEarlierHistory()
        let page = try #require(await Self.nextOlderPage(&events))
        #expect(page.turns == ["t36", "t37"])
        #expect(asks.all.count > askedAhead, "the page came from the Mac, not from the pages kept before the move")
        #expect(asks.all.dropFirst(askedAhead).first == anchor)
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
                while !whole {
                    whole = await cache.next(key, version: version, from: anchor) == .whole
                    if !whole { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the disk; the suite's time limit bounds it
                }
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
