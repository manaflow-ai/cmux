import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Opening a long agent chat on the phone (Leo, 2026-10-31: "i literally can't load in most of
/// my chats in ios just cuz my gui chats go so long. just... load it in smarter").
///
/// The phone used to read the newest 2000 records in five 400-record round trips, with no byte
/// cap, before it drew anything: 1.3-4.3 MB on the Mac's long chats, and a page that timed out
/// threw the whole read away. A chat whose newest turn ran longer than that showed nothing at
/// all, since records before any prompt have no turn to go in. The Mac's agent pane opens on
/// one byte-capped page (`maxBytes`, acpmux `daemon_chat_open.rs`) and pages older records as
/// the reader scrolls up; the phone does the same.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct LongChatOpenLiveTests {
    /// Every request the fake Mac answered: its method and params.
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(String, [String: Any])] = []
        func append(_ method: String, _ params: [String: Any]) { lock.withLock { seen.append((method, params)) } }
        var all: [(method: String, params: [String: Any])] { lock.withLock { seen.map { (method: $0.0, params: $0.1) } } }
        func count(_ method: String) -> Int { all.filter { $0.method == method }.count }
    }

    static let summary = AgentSessionSummary(id: "s7", name: "Fix", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                             workspaceTitle: "w", macName: "mini")

    /// Turn `n` of a chat of finished turns: its five records hold seqs 5n+1...5n+5.
    nonisolated static func turnRecords(_ n: Int) -> [(seq: Int, json: String)] {
        let seq = n * 5 + 1
        return [
            (seq, #"{"sessionId":"s1","seq":\#(seq),"at":1,"dir":"mux","kind":"user_message","msg":{"text":"prompt \#(n)","promptId":"p\#(n)","turnId":"t\#(n)"}}"#),
            (seq + 1, #"{"sessionId":"s1","seq":\#(seq + 1),"at":2,"dir":"mux","kind":"turn_started","msg":{"turnId":"t\#(n)"}}"#),
            (seq + 2, #"{"sessionId":"s1","seq":\#(seq + 2),"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"answer "}}}}}"#),
            (seq + 3, #"{"sessionId":"s1","seq":\#(seq + 3),"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(n)"}}}}}"#),
            (seq + 4, #"{"sessionId":"s1","seq":\#(seq + 4),"at":4,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"t\#(n)"}}"#),
        ]
    }

    /// A fake acpmux over `log` (records oldest first, by seq). `_acpmux/attach` and
    /// `_acpmux/events` answer the newest `limit` records before `beforeSeq` (the log's end when
    /// none), filtered to `user_message` when `kinds` asks for only that; `hasMore` says older
    /// ones exist. `maxBytes` is honoured as acpmux does (whole records, at least one).
    /// `pageLimit`: the most records any page holds, whatever the request's `limit` (pages that
    /// start inside a turn).
    /// What the fake does with a read of older history (`_acpmux/events` with a `beforeSeq`).
    enum OlderReads: Sendable {
        /// Answers it.
        case answer
        /// The first is an empty page with `hasMore` (a failed read), the rest are answered.
        case emptyOnce
        /// Every one is an empty page with `hasMore`: each read fails.
        case alwaysEmpty
        /// None is answered (a Mac that went quiet): the read stays on the wire.
        case never
    }

    nonisolated static func fakeAcpmux(_ log: [(seq: Int, json: String)], _ requests: Requests, pageLimit: Int = .max,
                                   emptyOlderPageOnce: Bool = false, older: OlderReads = .answer,
                                   turnOpener: Bool = false) -> MockMacLink {
        let older: OlderReads = emptyOlderPageOnce ? .emptyOnce : older
        return MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func page() -> String {
                let before = (params["beforeSeq"] as? NSNumber)?.intValue ?? Int.max
                let limit = min((params["limit"] as? NSNumber)?.intValue ?? 400, pageLimit)
                let maxBytes = (params["maxBytes"] as? NSNumber)?.intValue ?? Int.max
                let kinds = params["kinds"] as? [String] ?? []
                let promptsOnly = kinds == ["user_message"]
                let eligible = log.filter { $0.seq < before && (!promptsOnly || $0.json.contains(#""kind":"user_message""#)) }
                var picked: [(seq: Int, json: String)] = []
                var bytes = 0
                for record in eligible.reversed() {
                    guard picked.count < limit else { break }
                    if !picked.isEmpty, bytes + record.json.utf8.count > maxBytes { break }
                    bytes += record.json.utf8.count
                    picked.insert(record, at: 0)
                }
                let more = eligible.count > picked.count
                return #""hasMore":\#(more),"events":[\#(picked.map(\.json).joined(separator: ","))]"#
            }
            switch method {
            // A current Mac: it names its capabilities, so the attach the first connection
            // pipelines with `initialize` asks the kinds it serves and is read, not asked again
            // (#56036; a Mac naming none is an older one and is asked twice).
            case "initialize": return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":["elevation-cards-v1"]}}}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                requests.append(method, params)
                if turnOpener {
                    // As acpmux sends it (`requests/turn_opener.rs`): the prompt the page starts
                    // inside, when the page starts past a turn's prompt with older records.
                    let body = page()
                    let isPrompt = { (json: String) in json.contains(#""kind":"user_message""#) }
                    let limit = min((params["limit"] as? NSNumber)?.intValue ?? 400, pageLimit)
                    let maxBytes = (params["maxBytes"] as? NSNumber)?.intValue ?? Int.max
                    var count = 0, bytes = 0
                    for record in log.reversed() {
                        guard count < limit, count == 0 || bytes + record.json.utf8.count <= maxBytes else { break }
                        count += 1
                        bytes += record.json.utf8.count
                    }
                    let first = log.count - count
                    let opener = first > 0 && !isPrompt(log[first].json)
                        ? log[..<first].last { isPrompt($0.json) }?.json ?? "null" : "null"
                    return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"turnOpener":\#(opener),\#(body)}"#)]
                }
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},\#(page())}"#)]
            case "_acpmux/events":
                requests.append(method, params)
                if params["beforeSeq"] != nil {
                    switch older {
                    case .answer: break
                    case .emptyOnce where requests.count("_acpmux/events") == 1, .alwaysEmpty:
                        return [reply(#"{"events":[],"hasMore":true}"#)]
                    case .emptyOnce: break
                    case .never: return []
                    }
                }
                return [reply("{\(page())}")]
            default:
                return [reply("{}")]
            }
        }
    }

    /// Waits until `done`, with no deadline of its own: 10 s of the wall clock ended before a
    /// busy kit run's main actor had applied what a test waited for (cmux#40598). The suite's
    /// time limit bounds a hang.
    static func waitUntil(_ done: () -> Bool) async {
        while !done(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls the condition; the suite's time limit bounds it
        }
    }

    static func open(_ log: [(seq: Int, json: String)], _ requests: Requests, pageLimit: Int = .max,
                     emptyOlderPageOnce: Bool = false, older: OlderReads = .answer) async throws -> (AcpmuxHub, AgentChatStore) {
        let hub = AcpmuxHub()
        await hub.bind(try await fakeAcpmux(log, requests, pageLimit: pageLimit, emptyOlderPageOnce: emptyOlderPageOnce,
                                            older: older).openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: summary))
        return (hub, store)
    }

    /// A long chat opens on one byte-capped read of its newest records: no pages of older
    /// history before the first draw.
    @Test func longChatOpensOnOneBoundedRead() async throws {
        let requests = Requests()
        let log = (0..<1000).flatMap(Self.turnRecords)
        let (hub, store) = try await Self.open(log, requests)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t999" }
        // Let any further page reads of the open land before counting them.
        try await Task.sleep(for: .milliseconds(200))

        #expect(store.turns.last?.id == "t999")
        #expect(store.hasEarlierHistory)
        #expect(requests.count("_acpmux/attach") == 1)
        let attach = requests.all.first { $0.method == "_acpmux/attach" }?.params
        #expect((attach?["maxBytes"] as? NSNumber)?.intValue == 128 * 1024,
                "the open read has no byte cap: \(attach ?? [:])")
        #expect(requests.count("_acpmux/events") == 0,
                "the open read older pages before drawing: \(requests.all.map(\.method))")
    }

    /// A newest page that holds no prompt (one turn longer than the page: a coordinator's
    /// long run) still shows that turn: its prompt is read on its own, not every record
    /// between it and the page. Before, the records had no turn to go in and the chat
    /// opened empty.
    @Test func newestPageWithNoPromptShowsItsTurn() async throws {
        let requests = Requests()
        let prompt = (seq: 1, json: #"{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"keep going","promptId":"p0","turnId":"t0"}}"#)
        let chunks = (2...3000).map { seq in
            (seq: seq, json: #"{"sessionId":"s1","seq":\#(seq),"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"w\#(seq) "}}}}}"#)
        }
        let (hub, store) = try await Self.open([prompt] + chunks, requests)
        _ = hub
        await Self.waitUntil { store.turns.first?.id == "t0" }

        #expect(store.turns.map(\.id) == ["t0"])
        #expect(store.turns.first?.prompt == "keep going")
        // The newest words are there; the read stayed small (the attach, then the prompt alone).
        let text = store.turns.first?.items.compactMap { item -> String? in
            if case .message(_, let markdown) = item { markdown } else { nil }
        }.joined() ?? ""
        #expect(text.hasSuffix("w3000 "))
        #expect(requests.count("_acpmux/attach") == 1)
        let reads = requests.all.filter { $0.method == "_acpmux/events" }
        #expect(reads.count == 1)
        #expect(reads.first?.params["kinds"] as? [String] == ["user_message"])
    }

    /// The same chat against an acpmux that sends the turn's prompt with the page
    /// (`turnOpener`): the turn shows on the attach alone, no read of its own.
    @Test func newestPageWithNoPromptShowsItsTurnFromTheAttachsOpener() async throws {
        let requests = Requests()
        let prompt = (seq: 1, json: #"{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"keep going","promptId":"p0","turnId":"t0"}}"#)
        let chunks = (2...3000).map { seq in
            (seq: seq, json: #"{"sessionId":"s1","seq":\#(seq),"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"w\#(seq) "}}}}}"#)
        }
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux([prompt] + chunks, requests, turnOpener: true)
            .openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        await Self.waitUntil { store.turns.first?.id == "t0" }

        #expect(store.turns.map(\.id) == ["t0"])
        #expect(store.turns.first?.prompt == "keep going")
        #expect(!store.hasEarlierHistory, "the opener is the log's first record")
        #expect(requests.count("_acpmux/attach") == 1)
        #expect(requests.count("_acpmux/events") == 0, "the opener came with the attach: \(requests.all.map(\.method))")
    }

    /// A page that starts on a prompt needs no opener: acpmux sends null and nothing changes.
    @Test func aPageStartingOnAPromptIgnoresANullOpener() async throws {
        let requests = Requests()
        let (hub, store) = try await Self.open((0..<1000).flatMap(Self.turnRecords), requests)
        _ = hub
        let hub2 = AcpmuxHub()
        let requests2 = Requests()
        await hub2.bind(try await Self.fakeAcpmux((0..<1000).flatMap(Self.turnRecords), requests2, turnOpener: true)
            .openChannel(service: "acpmux", args: [:]))
        let store2 = AgentChatStore(source: hub2.source(sessionID: "s1", summary: Self.summary))
        await Self.waitUntil { store.turns.last?.id == "t999" && store2.turns.last?.id == "t999" }
        #expect(store2.turns.map(\.id) == store.turns.map(\.id))
        #expect(requests2.count("_acpmux/events") == 0)
    }

    /// Scrolling up reads the page before the oldest turn shown and puts whole turns in front,
    /// in order and drawn in place. Pages that start inside a turn are cut at their first
    /// prompt: the part before it comes, whole, with the page that holds its prompt.
    @Test func scrollingUpPutsWholeOlderTurnsInFront() async throws {
        let requests = Requests()
        let log = (0..<1000).flatMap(Self.turnRecords)
        // 398 records a page: each starts two records into a turn.
        let (hub, store) = try await Self.open(log, requests, pageLimit: 398)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t999" }
        let opened = store.turns.map(\.id)
        // The open page starts inside turn 920: its first whole turn is 921.
        #expect(opened.first == "t921")

        store.loadEarlier()
        #expect(store.isLoadingEarlier)
        await Self.waitUntil { store.turns.count > opened.count }

        let ids = store.turns.map(\.id)
        #expect(ids == (1000 - ids.count..<1000).map { "t\($0)" }, "turns missing, repeated or out of order: \(ids.prefix(4))")
        #expect(ids.first == "t842")
        // Turn 920, split across the two reads, is whole.
        let split = store.turns.first { $0.id == "t920" }
        let answer = split?.items.compactMap { item -> String? in
            if case .message(_, let markdown) = item { markdown } else { nil }
        }.joined()
        #expect(answer == "answer 920")
        #expect(split?.status == .completed)
        #expect(store.isReplayed("t842"))
        #expect(store.hasEarlierHistory)
        #expect(!store.isLoadingEarlier)
        // The first older read (the next one, read ahead, may be on the wire already).
        let older = requests.all.first { $0.method == "_acpmux/events" }
        #expect((older?.params["maxBytes"] as? NSNumber)?.intValue == 256 * 1024)
        #expect((older?.params["beforeSeq"] as? NSNumber)?.intValue == 921 * 5 + 1)
    }

    /// After a page shows, the one before it is read ahead and held: the next scroll up shows
    /// it at once, with no read of its own, and the records of the turn above a page that were
    /// read with it are not read again.
    @Test func theNextOlderPageIsReadAheadAndShownAtOnce() async throws {
        let requests = Requests()
        let log = (0..<1000).flatMap(Self.turnRecords)
        let (hub, store) = try await Self.open(log, requests, pageLimit: 398)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t999" }
        store.loadEarlier()
        await Self.waitUntil { store.turns.first?.id == "t842" }
        // The read ahead goes out after the page shows, from the oldest record read (the end of
        // turn 841, carried), and lands while the reader is still below.
        await Self.waitUntil { requests.count("_acpmux/events") == 2 }
        let ahead = requests.all.filter { $0.method == "_acpmux/events" }.last
        #expect((ahead?.params["beforeSeq"] as? NSNumber)?.intValue == 842 * 5 + 1 - 3)
        try await Task.sleep(for: .milliseconds(100)) // test: lets the read ahead land

        store.loadEarlier()
        await Self.waitUntil { !store.isLoadingEarlier && store.turns.first?.id != "t842" }
        let ids = store.turns.map(\.id)
        #expect(ids == (1000 - ids.count..<1000).map { "t\($0)" }, "turns missing, repeated or out of order: \(ids.prefix(4))")
        // The held page showed with no read of its own: the only new read is the next one ahead.
        await Self.waitUntil { requests.count("_acpmux/events") == 3 }
        try await Task.sleep(for: .milliseconds(100)) // test: no further read goes out
        #expect(requests.count("_acpmux/events") == 3)
        let split = store.turns.first { $0.id == "t841" }
        #expect(split?.status == .completed, "the carried end of turn 841 was lost")
    }

    /// A malformed or transient empty _acpmux/events page with hasMore:true
    /// is a failed read, not proof that the chat has reached its first turn.
    @Test func anEmptyOlderPageWithHasMoreKeepsHistoryRetryable() async throws {
        let requests = Requests()
        let log = (0..<100).flatMap(Self.turnRecords)
        let (hub, store) = try await Self.open(log, requests, pageLimit: 398, emptyOlderPageOnce: true)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t99" }
        #expect(store.hasEarlierHistory)
        let before = store.turns.map(\.id)

        store.loadEarlier()
        await Self.waitUntil { !store.isLoadingEarlier }
        #expect(store.hasEarlierHistory, "an empty page with hasMore erased the old-history cursor")
        #expect(store.turns.map(\.id) == before)

        // The same cursor succeeds when the transient bad page is gone.
        store.loadEarlier()
        await Self.waitUntil { store.turns.first?.id == "t0" }
        #expect(store.turns.map(\.id) == (0..<100).map { "t\($0)" })
        #expect(!store.hasEarlierHistory)
        #expect(requests.count("_acpmux/events") >= 2)
    }

    /// A failed older read is not tried again at once: each next read waits 250 ms after the
    /// last failure, doubling, so a reader resting near the top of a chat whose reads fail (the
    /// list asks on every scroll step and reload) does not send a read per frame. Before, every
    /// ask after a failure read again at once.
    @Test func aFailedOlderReadWaitsBeforeTheNext() async throws {
        let requests = Requests()
        let log = (0..<100).flatMap(Self.turnRecords)
        let (hub, store) = try await Self.open(log, requests, pageLimit: 398, older: .alwaysEmpty)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t99" }
        store.loadEarlier()
        await Self.waitUntil { requests.count("_acpmux/events") == 1 && !store.isLoadingEarlier }
        #expect(store.hasEarlierHistory, "a failed read ended older history")
        // Asks one every 5 ms (a scroll step or reload each) until the read after the delay goes
        // out: with no delay the very next ask read again, so a burst shows here. A busy run only
        // makes the wait longer; the read is awaited, not given a fixed second (a loaded runner
        // let a fixed second pass before the 250 ms retry's request arrived).
        let deadline = ContinuousClock.now + .seconds(30)
        while requests.count("_acpmux/events") < 2, ContinuousClock.now < deadline {
            store.loadEarlier()
            try await Task.sleep(for: .milliseconds(5)) // test: a scroll step's spacing
        }
        #expect(requests.count("_acpmux/events") == 2, "an ask after the delay never read again")
        // That read fails too, so the next waits 500 ms from its failure, which lands after its
        // request: 400 ms more of asks send nothing, however slow the run.
        let start = ContinuousClock.now
        while start.duration(to: .now) < .milliseconds(400) {
            store.loadEarlier()
            try await Task.sleep(for: .milliseconds(5)) // test: a scroll step's spacing
        }
        let reads = requests.count("_acpmux/events")
        #expect(reads == 2, "\(reads) older reads where the doubled delay allows 2")
    }

    /// A chat that closes while an older read is on the wire (a slow link, a quiet Mac) stops
    /// the read: its request is cancelled and nothing is held for a chat nobody reads. Before,
    /// the read ran on to its 30 s timeout.
    @Test func closingTheChatCancelsTheOlderRead() async throws {
        let requests = Requests()
        let log = (0..<100).flatMap(Self.turnRecords)
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(log, requests, pageLimit: 398, older: .never)
            .openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        var store: AgentChatStore? = AgentChatStore(source: source)
        await Self.waitUntil { store?.turns.last?.id == "t99" }
        store?.loadEarlier()
        await Self.waitUntil { requests.count("_acpmux/events") == 1 }
        #expect(source.isReadingEarlier)
        store = nil
        await Self.waitUntil { !source.isReadingEarlier }
        #expect(!source.isReadingEarlier, "the older read outlived its chat")
    }

    /// Scrolling to the start: the last page says nothing older remains.
    @Test func scrollingToTheStartEndsEarlierHistory() async throws {
        let requests = Requests()
        let log = (0..<100).flatMap(Self.turnRecords)
        let (hub, store) = try await Self.open(log, requests, pageLimit: 398)
        _ = hub
        await Self.waitUntil { store.turns.last?.id == "t99" }
        #expect(store.hasEarlierHistory)
        store.loadEarlier()
        await Self.waitUntil { store.turns.first?.id == "t0" }
        #expect(store.turns.map(\.id) == (0..<100).map { "t\($0)" })
        #expect(!store.hasEarlierHistory)
        let reads = requests.count("_acpmux/events")
        store.loadEarlier()
        try await Task.sleep(for: .milliseconds(100))
        #expect(requests.count("_acpmux/events") == reads, "read again past the start")
    }

    /// A message steered into a running turn is a `user_message` too, but starts no turn:
    /// pages are never cut at one, and a long turn's opener is its real prompt.
    @Test func steeredMessagesAreNotTurnStarts() async throws {
        let steer = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"seq":9,"dir":"mux","kind":"user_message","msg":{"text":"also check x","steer":true,"promptId":"ps","turnId":"t0"}}"#.utf8))
        let prompt = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"seq":1,"dir":"mux","kind":"user_message","msg":{"text":"go","promptId":"p0","turnId":"t0"}}"#.utf8))
        #expect(!AcpmuxSessionSource.isPrompt(steer))
        #expect(AcpmuxSessionSource.isPrompt(prompt))

        // One long turn with a steer near its end: the open shows the turn under its prompt.
        let requests = Requests()
        let first = (seq: 1, json: #"{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"keep going","promptId":"p0","turnId":"t0"}}"#)
        var log = [first]
        for seq in 2...3000 {
            if seq == 2990 {
                log.append((seq, #"{"sessionId":"s1","seq":2990,"at":2,"dir":"mux","kind":"user_message","msg":{"text":"also check x","steer":true,"promptId":"ps","turnId":"t0"}}"#))
            } else {
                log.append((seq, #"{"sessionId":"s1","seq":\#(seq),"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"w\#(seq) "}}}}}"#))
            }
        }
        let (hub, store) = try await Self.open(log, requests)
        _ = hub
        await Self.waitUntil { store.turns.first?.id == "t0" }
        #expect(store.turns.map(\.id) == ["t0"])
        #expect(store.turns.first?.prompt == "keep going")
    }
}
