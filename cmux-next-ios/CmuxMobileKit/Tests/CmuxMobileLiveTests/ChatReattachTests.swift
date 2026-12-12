import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// An open chat after its channel came back (Aziz, 2026-12-11, 44 minutes on cellular: 18 links to
/// the Mac). It asks only for the records after the last one it holds, shows each once and in
/// order, and says on the timeline whether it resumed or was read again (``ChatReattach``).
///
/// The fake Mac here pages as acpmux does (`_acpmux/attach`, cmux-tui acpmux server/requests.rs):
/// `afterSeq` alone reads forward, oldest first; with a `beforeSeq` too it reads the newest records
/// between them; the reply says the log's end (`lastSeq`) and how far the page holds (`pageThrough`).
@MainActor
@Suite(.timeLimit(.minutes(2))) struct ChatReattachTests {
    typealias Long = LongChatOpenLiveTests
    typealias Kept = AgentKeptTranscriptTests

    /// What a fake Mac's acpmux can do.
    enum Mac: Sendable {
        /// Today's: reads tail-first when given both cursors.
        case current
        /// Ignores `beforeSeq` beside an `afterSeq`: every such read is forward.
        case forwardOnly
    }

    nonisolated static func acpmux(_ log: [(seq: Int, json: String)], _ requests: Long.Requests, _ mac: Mac = .current) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func page() -> String {
                let after = (params["afterSeq"] as? NSNumber)?.intValue
                var before = (params["beforeSeq"] as? NSNumber)?.intValue
                if mac == .forwardOnly, after != nil { before = nil }
                let limit = (params["limit"] as? NSNumber)?.intValue ?? 400
                let maxBytes = (params["maxBytes"] as? NSNumber)?.intValue ?? Int.max
                let promptsOnly = params["kinds"] as? [String] == ["user_message"]
                let eligible = log.filter { record in
                    record.seq > (after ?? 0) && record.seq < (before ?? Int.max)
                        && (!promptsOnly || record.json.contains(#""kind":"user_message""#))
                }
                let newest = after == nil || before != nil
                var picked: [(seq: Int, json: String)] = []
                var bytes = 0
                for record in newest ? eligible.reversed() : eligible {
                    guard picked.count < limit else { break }
                    if !picked.isEmpty, bytes + record.json.utf8.count > maxBytes { break }
                    bytes += record.json.utf8.count
                    if newest { picked.insert(record, at: 0) } else { picked.append(record) }
                }
                let more = eligible.count > picked.count
                let last = log.last?.seq ?? 0
                // acpmux `reads_to_end`: a newest page asked past the log's end holds to it.
                let toEnd = before.map { $0 > last } ?? (after == nil || !more)
                let through = toEnd ? last : (picked.last?.seq ?? 0)
                return #""hasMore":\#(more),"lastSeq":\#(last),"pageThrough":\#(through),"events":[\#(picked.map(\.json).joined(separator: ","))]"#
            }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                requests.append(method, params)
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},\#(page())}"#)]
            case "_acpmux/events":
                requests.append(method, params)
                return [reply("{\(page())}")]
            default:
                return [reply("{}")]
            }
        }
    }

    static func bind(_ hub: AcpmuxHub, _ turns: Range<Int>, _ requests: Long.Requests, _ mac: Mac = .current) async throws {
        await hub.bind(try await acpmux(turns.flatMap(Long.turnRecords), requests, mac).openChannel(service: "acpmux", args: [:]))
    }

    /// The turns a store shows, which must be every turn once, oldest first.
    static func expectTurns(_ store: AgentChatStore, _ turns: Range<Int>) {
        #expect(store.turns.map(\.id) == turns.map { "t\($0)" })
    }

    static func number(_ params: [String: Any], _ key: String) -> Int? { (params[key] as? NSNumber)?.intValue }

    // MARK: The link came back

    @Test func aReconnectAsksOnlyForWhatCameSince() async throws {
        let hub = AcpmuxHub()
        try await Self.bind(hub, 0..<5, Long.Requests())
        let source = hub.source(sessionID: "s1", summary: Long.summary)
        let store = AgentChatStore(source: source)
        await Long.waitUntil { store.turns.last?.id == "t4" && !store.isLoadingHistory }
        // A first open says nothing: there was nothing to resume.
        #expect(source.lastReattach == nil)

        await hub.bind(nil)
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<7, requests)
        await Long.waitUntil { store.turns.last?.id == "t6" && !store.isLoadingHistory }

        Self.expectTurns(store, 0..<7)
        #expect(requests.count("_acpmux/attach") == 1)
        #expect(requests.count("_acpmux/events") == 0)
        #expect(Self.number(try #require(requests.all.first).params, "afterSeq") == 25)
        #expect(source.lastReattach == ChatReattach(state: .resumed, trigger: .link, requests: 1, records: 10, behind: 10))
        #expect(source.lastReattach?.resumed == true)
    }

    @Test func aReconnectWithNothingNewReadsNoRecord() async throws {
        let hub = AcpmuxHub()
        try await Self.bind(hub, 0..<5, Long.Requests())
        let source = hub.source(sessionID: "s1", summary: Long.summary)
        let store = AgentChatStore(source: source)
        await Long.waitUntil { store.turns.last?.id == "t4" && !store.isLoadingHistory }

        await hub.bind(nil)
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<5, requests)
        await Long.waitUntil { source.lastReattach != nil && !store.isLoadingHistory }

        Self.expectTurns(store, 0..<5)
        #expect(requests.all.count == 1)
        #expect(source.lastReattach == ChatReattach(state: .resumed, trigger: .link, requests: 1, records: 0, behind: 0))
    }

    /// More than one page came while the link was down: the newest records show at once and the
    /// ones between fill in behind them. Still a resume: nothing the chat held is read again.
    @Test func aLongGapIsATailAndEveryTurnShowsOnce() async throws {
        let hub = AcpmuxHub()
        try await Self.bind(hub, 0..<5, Long.Requests())
        let source = hub.source(sessionID: "s1", summary: Long.summary)
        let store = AgentChatStore(source: source)
        await Long.waitUntil { store.turns.last?.id == "t4" && !store.isLoadingHistory }

        await hub.bind(nil)
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<300, requests)
        await Long.waitUntil { store.turns.count == 300 && source.gapFill == nil && !store.isLoadingHistory }

        Self.expectTurns(store, 0..<300)
        #expect(source.lastReattach?.state == .tail)
        #expect(source.lastReattach?.resumed == true)
        #expect(source.lastReattach?.behind == 1475)
        // No request reads a record the chat held: every cursor is at or past its last one.
        for request in requests.all {
            #expect((Self.number(request.params, "afterSeq") ?? 0) >= 25)
        }
    }

    /// The Mac's log went back past what the chat holds (a machine restored from an older disk):
    /// the one case a live chat is read again.
    @Test func aRewoundLogIsReadAgainAndSaysSo() async throws {
        let hub = AcpmuxHub()
        try await Self.bind(hub, 0..<5, Long.Requests())
        let source = hub.source(sessionID: "s1", summary: Long.summary)
        let store = AgentChatStore(source: source)
        final class Holder { var store: AgentChatStore? }
        let holder = Holder()
        holder.store = store
        source.onReset = { holder.store = AgentChatStore(source: source) }
        await Long.waitUntil { store.turns.last?.id == "t4" && !store.isLoadingHistory }

        await hub.bind(nil)
        try await Self.bind(hub, 0..<2, Long.Requests())
        await Long.waitUntil { holder.store?.turns.count == 2 && holder.store?.isLoadingHistory == false }

        #expect(holder.store?.turns.map(\.id) == ["t0", "t1"])
        #expect(source.lastReattach?.state == .reread)
        #expect(source.lastReattach?.reread == .rewound)
        #expect(source.lastReattach?.resumed == false)
        #expect(source.lastReattach?.requests == 2)
    }

    // MARK: Opening on a kept copy

    static func keptChat(turns: Range<Int>) throws -> (AcpmuxHub, AcpmuxSessionSource, AgentTranscriptCache) {
        let cache = Kept.cache()
        let key = try #require(AgentTranscriptCache.key(accountID: "acct", macID: "mac1", tabID: "s7"))
        cache.save(key, sessionID: "s1", earlier: false, records: Kept.json(turns.flatMap(Long.turnRecords)))
        let hub = Kept.hub(cache)
        return (hub, hub.source(sessionID: "s1", summary: Kept.summary), cache)
    }

    @Test func aKeptCopyAFewTurnsBehindResumes() async throws {
        let (hub, source, cache) = try Self.keptChat(turns: 0..<5)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let store = AgentChatStore(source: source)
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<7, requests)
        await Long.waitUntil { store.turns.last?.id == "t6" && !store.isLoadingHistory }

        Self.expectTurns(store, 0..<7)
        #expect(requests.all.count == 1)
        #expect(Self.number(try #require(requests.all.first).params, "afterSeq") == 25)
        #expect(source.lastReattach == ChatReattach(state: .resumed, trigger: .kept, requests: 1, records: 10, behind: 10))
    }

    /// A kept copy more than a page behind is dropped and the chat opens on the Mac's newest page.
    /// That page is the one the catch-up read: before, the catch-up read forward (400 records, no
    /// byte cap), threw the page away and read the newest one after it.
    @Test func aKeptCopyFarBehindOpensOnThePageItRead() async throws {
        let (hub, source, cache) = try Self.keptChat(turns: 0..<1)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        final class Holder { var store: AgentChatStore?; var resets = 0 }
        let holder = Holder()
        holder.store = AgentChatStore(source: source)
        source.onReset = {
            holder.resets += 1
            holder.store = AgentChatStore(source: source)
        }
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<1000, requests)
        await Long.waitUntil { holder.resets == 1 && holder.store?.turns.last?.id == "t999" && holder.store?.isLoadingHistory == false }

        let store = try #require(holder.store)
        #expect(holder.resets == 1)
        #expect(store.turns.first?.id != "t0")
        #expect(store.turns.map(\.id) == Array(store.turns.map(\.id).sorted { Int($0.dropFirst())! < Int($1.dropFirst())! }))
        #expect(Set(store.turns.map(\.id)).count == store.turns.count)
        #expect(store.hasEarlierHistory)
        let attaches = requests.all.filter { $0.method == "_acpmux/attach" }
        #expect(attaches.count == 1)
        #expect(Self.number(try #require(attaches.first).params, "afterSeq") == 5)
        #expect(attaches.first?.params["maxBytes"] != nil)
        // Read as an open's page: a streamed reply's chunks joined.
        #expect(attaches.first?.params["joinChunks"] as? Bool == true)
        #expect(requests.count("_acpmux/events") == 0)
        #expect(source.lastReattach == ChatReattach(state: .reread, trigger: .kept, reread: .keptTooOld, requests: 1, records: 400, behind: 4995))
    }

    /// A Mac that reads forward only sent the oldest records after the kept copy, not the newest:
    /// the newest page is read next, as it always was.
    @Test func aKeptCopyFarBehindAForwardOnlyMacReadsTheNewestPageNext() async throws {
        let (hub, source, cache) = try Self.keptChat(turns: 0..<1)
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        final class Holder { var store: AgentChatStore? }
        let holder = Holder()
        holder.store = AgentChatStore(source: source)
        source.onReset = { holder.store = AgentChatStore(source: source) }
        let requests = Long.Requests()
        try await Self.bind(hub, 0..<1000, requests, .forwardOnly)
        await Long.waitUntil { holder.store?.turns.last?.id == "t999" && holder.store?.isLoadingHistory == false }

        let store = try #require(holder.store)
        #expect(store.turns.first?.id != "t0")
        #expect(Set(store.turns.map(\.id)).count == store.turns.count)
        let attaches = requests.all.filter { $0.method == "_acpmux/attach" }
        #expect(attaches.count == 2)
        #expect(attaches.last?.params["afterSeq"] == nil)
        #expect(source.lastReattach?.state == .reread)
        #expect(source.lastReattach?.reread == .keptTooOld)
        #expect(source.lastReattach?.requests == 2)
    }
}
