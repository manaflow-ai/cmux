import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Lean history pages (acpmux `events-lean-v1`), through the real hub and chat source against a
/// fake acpmux. A Mac that serves them gets `lean: true` on the chat's older reads, which leave out
/// what the chat never draws (on Aziz's 107,000-record Codex chat: 47,568 records to 7,465, the
/// Mac's whole-history time 2.4 s to 1.5 s). The tap-to-load-full read stays whole, pages kept on
/// disk are keyed lean so lean and whole pages never mix, and an older Mac is asked as before.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ChatLeanPagesLiveTests {
    typealias Long = ChatLongTurnOlderPageLiveTests
    typealias Ahead = ChatPagesAheadLiveTests

    /// What the fake was asked on `_acpmux/events`: each read's `lean`, and whether it was the
    /// one-record full-output read (`afterSeq`, `limit: 1`, no `kinds`). A turn's prompt read
    /// (`kinds: ["user_message"]`) is neither: it has nothing lean leaves out.
    final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(lean: Bool?, full: Bool)] = []
        func append(_ lean: Bool?, full: Bool) { lock.withLock { seen.append((lean, full)) } }
        var history: [Bool?] { lock.withLock { seen.filter { !$0.full }.map(\.lean) } }
        var full: [Bool?] { lock.withLock { seen.filter(\.full).map(\.lean) } }
    }

    /// `Long.log`'s chat, from a Mac that says `events-lean-v1` when `serves`.
    nonisolated static func fakeAcpmux(_ asks: Asks, serves: Bool) -> MockMacLink {
        let log = Long.log, seqs = log.map(Long.seq)
        let newestPrompt = Long.newestPrompt(in: log)
        let capabilities = serves ? #","_meta":{"acpmux":{"capabilities":["events-lean-v1"]}}"# : ""
        return MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            let params = object["params"] as? [String: Any]
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1\#(capabilities)}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                let newest = zip(log, seqs).filter { $0.1 >= newestPrompt }.map(\.0).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":true,"events":[\#(newest)]}"#)]
            case "_acpmux/events":
                let lean = params?["lean"] as? Bool
                let full = params?["kinds"] == nil && (params?["limit"] as? NSNumber)?.intValue == 1
                let onlyUser = (params?["kinds"] as? [String]) == ["user_message"]
                if !onlyUser { asks.append(lean, full: full) }
                let after = (params?["afterSeq"] as? NSNumber)?.intValue ?? 0
                let before = (params?["beforeSeq"] as? NSNumber)?.intValue ?? Int.max
                let limit = full ? 1 : onlyUser ? (params?["limit"] as? NSNumber)?.intValue ?? 16 : Long.perPage
                let below = zip(log, seqs).filter { $0.1 > after && $0.1 < before && (!onlyUser || Long.isUserMessage($0.0)) }.map(\.0)
                let page = full ? Array(below.prefix(1)) : Array(below.suffix(limit))
                let said = lean == true ? #","lean":true"# : ""
                return [reply(#"{"hasMore":\#(below.count > page.count),"events":[\#(page.joined(separator: ","))]\#(said)}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    /// A Mac that serves lean pages: every older read asks for them, the full-output read does
    /// not, and the chat shows the same turns as from an older Mac.
    @Test func aLeanMacIsAskedForLeanOlderPagesAndAWholeFullOutput() async throws {
        let asks = Asks()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(asks, serves: true).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = try #require(await Ahead.firstBatch(&events))

        source.loadEarlierHistory()
        let long = try #require(await Ahead.nextOlderPage(&events))
        #expect(long.turns.first == "t1")
        let pages = asks.history
        #expect(!pages.isEmpty)
        #expect(pages.allSatisfy { $0 == true }, "every history read is lean: \(pages)")

        _ = await source.fullToolOutput(ACPToolOutputCut(bytes: 1, seq: 7))
        #expect(asks.full == [nil], "the full-output read stays whole")
        #expect(AcpmuxSessionSource.pagesShape(hub).hasSuffix("|lean"))
        #expect(AcpmuxSessionSource.pagesShapes.contains(AcpmuxSessionSource.pagesShape(hub)))
    }

    /// An older Mac (no `events-lean-v1`) is asked exactly as before, and its kept pages keep
    /// their old key, so pages already on a phone stay readable.
    @Test func anOlderMacIsAskedAsBefore() async throws {
        let asks = Asks()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fakeAcpmux(asks, serves: false).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        defer { withExtendedLifetime((hub, source)) {} }
        var events = source.events().makeAsyncIterator()
        _ = try #require(await Ahead.firstBatch(&events))

        source.loadEarlierHistory()
        let long = try #require(await Ahead.nextOlderPage(&events))
        #expect(long.turns.first == "t1")
        #expect(asks.history.allSatisfy { $0 == nil }, "no lean key to an older Mac: \(asks.history)")
        #expect(!AcpmuxSessionSource.pagesShape(hub).contains("lean"))
        #expect(AcpmuxSessionSource.pagesShapes.contains(AcpmuxSessionSource.pagesShape(hub)))
    }
}
