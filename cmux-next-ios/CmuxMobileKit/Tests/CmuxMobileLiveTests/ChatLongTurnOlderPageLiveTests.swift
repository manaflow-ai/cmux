import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A turn longer than many older pages, through the real hub and chat source against a fake
/// acpmux. Aziz's Codex chat of 2026-12-18 is two turns, the first of them 107,000 records: its
/// first older page read back through all of it, 353 reads and 83 MB before anything showed, and
/// the chat sat on its spinner ("sometimes it gets stuck and doesn't fetch"). The older page now
/// shows after one page and the turn's prompt, whatever the turn's length, and the pages kept
/// ahead skip the turn's middle the same way.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct ChatLongTurnOlderPageLiveTests {
    typealias Open = ChatOpenSnapshotLiveTests
    typealias Ahead = ChatPagesAheadLiveTests

    /// Records of the long turn after its prompt and start, and the steered messages among them
    /// (user messages that are not its prompt: more than one user-message read holds).
    nonisolated static let longTurnRecords = 2_000
    nonisolated static let steers = 20
    /// Records one `_acpmux/events` page holds: a byte-capped page of a turn of tool calls.
    nonisolated static let perPage = 100

    /// The chat: turn t0 (seqs 1-5), the long turn t1 from seq 6, then the newest turn t2.
    nonisolated static let log = makeLog(olderTurn: true)
    /// The chat whose long turn t1 is its first (Aziz's chat of 2026-12-18), from seq 1.
    nonisolated static let firstLongLog = makeLog(olderTurn: false)

    nonisolated static func makeLog(olderTurn: Bool) -> [String] {
        var records = olderTurn ? Open.turnRecords(0) : []
        var seq = olderTurn ? 6 : 1
        func add(_ kind: String, _ dir: String, _ msg: String) {
            records.append(#"{"sessionId":"s1","seq":\#(seq),"at":1,"dir":"\#(dir)","kind":"\#(kind)","msg":\#(msg)}"#)
            seq += 1
        }
        add("user_message", "mux", #"{"text":"prompt 1","promptId":"p1","turnId":"t1"}"#)
        add("turn_started", "mux", #"{"turnId":"t1"}"#)
        for n in 0 ..< longTurnRecords {
            if n % (longTurnRecords / steers) == 0 {
                add("user_message", "mux", #"{"text":"steer \#(n)","promptId":"s\#(n)","turnId":"t1","steer":true}"#)
            }
            add("agent_message_chunk", "in", #"{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"step \#(n) "}}}}"#)
        }
        add("turn_result", "mux", #"{"status":"completed","turnId":"t1"}"#)
        add("user_message", "mux", #"{"text":"prompt 2","promptId":"p2","turnId":"t2"}"#)
        add("turn_started", "mux", #"{"turnId":"t2"}"#)
        add("turn_result", "mux", #"{"status":"cancelled","turnId":"t2"}"#)
        return records
    }

    nonisolated static func seq(_ record: String) -> Int {
        let object = try? JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any]
        return (object?["seq"] as? NSNumber)?.intValue ?? 0
    }

    nonisolated static func isUserMessage(_ record: String) -> Bool { record.contains(#""kind":"user_message""#) }
    /// The newest turn's prompt in `log`: the attach shows from it, and older pages are read before it.
    nonisolated static func newestPrompt(in log: [String]) -> Int { log.filter(isUserMessage).map(seq).last! }
    nonisolated static var anchor: Int { newestPrompt(in: log) }

    /// What the fake was asked: each `_acpmux/events` read's `beforeSeq`, and whether it read user messages only.
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(before: Int, userMessages: Bool)] = []
        private var middle: [Int] = []
        func append(_ before: Int, _ userMessages: Bool) { lock.withLock { seen.append((before, userMessages)) } }
        /// A read of a long turn's middle (`afterSeq` and `beforeSeq`): the read-ahead fills it once
        /// the pages above are on disk, and the reader's opened fold asks for it.
        func appendMiddle(_ before: Int) { lock.withLock { middle.append(before) } }
        var middleReads: [Int] { lock.withLock { middle } }
        var pages: [Int] { lock.withLock { seen.filter { !$0.userMessages }.map(\.before) } }
        var userMessageReads: [Int] { lock.withLock { seen.filter(\.userMessages).map(\.before) } }
        var count: Int { lock.withLock { seen.count } }
    }

    /// A fake acpmux holding `log`: the attach answers the newest turn, each page the newest
    /// ``perPage`` records before `beforeSeq`, and a `kinds: ["user_message"]` read the newest
    /// `limit` user messages before it (`ignoresKinds`: the newest `limit` records of any kind, as
    /// a Mac that does not filter by kind sends them).
    nonisolated static func fakeAcpmux(_ reads: Reads, stamp: Int?, log: [String] = ChatLongTurnOlderPageLiveTests.log, ignoresKinds: Bool = false) -> MockMacLink {
        let said = stamp.map { #","logStamp":\#($0)"# } ?? ""
        let seqs = log.map(seq)
        let newestPrompt = Self.newestPrompt(in: log)
        return MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            let params = object["params"] as? [String: Any]
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                if (params?["afterSeq"] as? NSNumber)?.intValue ?? 0 > 0 {
                    return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"events":[]\#(said)}"#)]
                }
                let newest = zip(log, seqs).filter { $0.1 >= newestPrompt }.map(\.0).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":true,"events":[\#(newest)]\#(said)}"#)]
            case "_acpmux/events":
                let before = (params?["beforeSeq"] as? NSNumber)?.intValue ?? 0
                let after = (params?["afterSeq"] as? NSNumber)?.intValue ?? 0
                let onlyUser = (params?["kinds"] as? [String]) == ["user_message"]
                if params?["afterSeq"] != nil { reads.appendMiddle(before) } else { reads.append(before, onlyUser) }
                let limit = onlyUser ? (params?["limit"] as? NSNumber)?.intValue ?? 16 : perPage
                let below = zip(log, seqs).filter { $0.1 > after && $0.1 < before && (!onlyUser || ignoresKinds || isUserMessage($0.0)) }.map(\.0)
                let page = below.suffix(limit)
                return [reply(#"{"hasMore":\#(below.count > page.count),"createdAt":1,"events":[\#(page.joined(separator: ","))]\#(said)}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    /// The bug: the first older page above a long turn read back through all of it. It shows after
    /// one page and the turn's prompt (two user-message reads past its steers), not one read per
    /// ``perPage`` records of the turn (21 before), and the page after it is the turn before.
    @Test func theOlderPageAboveALongTurnShowsAfterOnePageAndItsPrompt() async throws {
        let reads = Reads()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(reads, stamp: nil).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        // Time to first content: the open shows the newest turn after its one attach, no read before it.
        let first = try #require(await Ahead.firstBatch(&events))
        #expect(Open.userMessages(first) == ["t2"])
        #expect(reads.count == 0, "the open read nothing besides its attach")

        source.loadEarlierHistory()
        let long = try #require(await Ahead.nextOlderPage(&events))
        #expect(long.turns.first == "t1", "the long turn shows under its prompt")
        #expect(long.hasEarlier)
        // One page of the long turn, not every page of it (the page after it, before the long turn's
        // prompt, may already be on its way: the source reads one page ahead).
        #expect(reads.pages.first == Self.anchor)
        #expect(reads.pages.allSatisfy { $0 == Self.anchor || $0 == 6 }, "no page inside the long turn: \(reads.pages)")
        #expect(reads.userMessageReads.count == 2, "its prompt, past the steered messages: \(reads.userMessageReads)")

        source.loadEarlierHistory()
        let oldest = try #require(await Ahead.nextOlderPage(&events))
        #expect(oldest.turns == ["t0"])
        #expect(!oldest.hasEarlier)
        #expect(reads.pages == [Self.anchor, 6], "the next page is the one before the long turn's prompt")
    }

    /// Aziz's chat: the long turn is the chat's first. Its page says nothing is older, and the chat
    /// asks for nothing before its prompt (no "Load earlier" over an empty read).
    @Test func aLongFirstTurnEndsTheChatsHistoryAtItsPrompt() async throws {
        let reads = Reads()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(reads, stamp: nil, log: Self.firstLongLog).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = try #require(await Ahead.firstBatch(&events))

        source.loadEarlierHistory()
        let long = try #require(await Ahead.nextOlderPage(&events))
        #expect(long.turns.first == "t1")
        #expect(!long.hasEarlier, "the long turn's prompt is the chat's first")
        #expect(reads.pages == [Self.newestPrompt(in: Self.firstLongLog)], "nothing read before the prompt: \(reads.pages)")
    }

    /// A Mac that does not filter by kind answers the prompt read with records of every kind: the
    /// search gives up at once (it would page back through the turn a few records a read), and the
    /// turn is read back page by page as before: the page that reaches its prompt here reaches the
    /// chat's start too, so the long turn and the one before it land together, in order.
    @Test func aMacThatIgnoresKindsStillLandsTheLongTurn() async throws {
        let reads = Reads()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(reads, stamp: nil, ignoresKinds: true).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = try #require(await Ahead.firstBatch(&events))

        source.loadEarlierHistory()
        let page = try #require(await Ahead.nextOlderPage(&events))
        let turns = page.turns.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        #expect(turns == ["t0", "t1"])
        #expect(!page.hasEarlier)
        #expect(reads.userMessageReads.count == 1, "the search stopped at the first answer of other kinds")
        #expect(reads.pages.count > 2, "the turn was read back page by page, as before: \(reads.pages)")
    }

    /// The pages kept ahead read the long turn as the reader does: its newest page, its prompt,
    /// then the turn before, never the records between (the read-ahead walked all 83 MB of
    /// Aziz's chat to disk). Scrolling up then asks the Mac nothing.
    @Test func thePagesKeptAheadSkipALongTurnsMiddleAndServeTheReaderOffDisk() async throws {
        let directory = Ahead.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
        let reads = Reads()
        let (hub, source) = try await Ahead.opened(Self.fakeAcpmux(reads, stamp: 0), cache: cache)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = try #require(await Ahead.firstBatch(&events))

        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "tab1"))
        let version = ChatPagesVersion(sessionID: "s1", stamp: 0, shape: AcpmuxSessionSource.pagesShape(hub))
        await Ahead.whole(cache, key, version, below: Self.anchor)
        #expect(reads.pages == [Self.anchor, 6], "read ahead: the long turn's newest page, then the turn before its prompt")
        #expect(reads.userMessageReads.count == 2)

        let asked = reads.count
        let scrolled = await Ahead.scrollUp(source, &events)
        // Each turn once, in order (the long turn's steered messages are user messages of it too).
        let turns = scrolled.shown.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        #expect(turns == ["t0", "t1"])
        #expect(!scrolled.hasEarlier)
        #expect(reads.count == asked, "scrolling up came off disk")

        // Then, with nobody asking, the long turn's middle: on disk before any fold opens on it.
        let ahead = try #require(source.keptAhead)
        // A wait, not a time held: beside the kit's other suites the read-ahead's turns on the main
        // actor come late (the whole test took 3 s on one Mac and 27 s on another).
        await ChatLongTurnMiddleLiveTests.until(seconds: 75) { ahead.state == .whole }
        #expect(ahead.state == .whole)
        #expect(!reads.middleReads.isEmpty, "the read-ahead read the long turn's middle")
        let turn = try #require(ahead.longTurns[6])
        #expect(reads.middleReads.first == turn, "newest first, from the records shown: \(reads.middleReads.prefix(3))")
    }
}
