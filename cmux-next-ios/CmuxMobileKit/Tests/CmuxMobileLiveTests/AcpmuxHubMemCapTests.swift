import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// MEM-CAP (acceptance.md, amendment 2026-12-02): the phone's link hub holds at most a stated
/// number of chat summaries, whatever the Mac has. Before, `readRest` read every page of the
/// Mac's list after the watch's first and the hub held every row: 10,000 chats held 10,000
/// summaries for as long as the app ran. These tests use only the hub's own surface, so they run
/// on a build without the cap too, where they fail.
@MainActor
@Suite(.serialized) struct AcpmuxHubMemCapTests {
    /// The cap the hub must keep (`AcpmuxSessionCap.limit`; `AcpmuxHubPinTests` checks they agree).
    static let cap = 1024

    /// A Mac's acpmux with `count` chats `s0` (newest) to `s<count-1>`, served a page at a time from
    /// numbers, so the test itself holds no list. Every `pendingEvery`th chat (`s<k*n-1>`) waits on
    /// an ask. `capabilities`: what `initialize` lists. Every request is recorded.
    // crash-allow: every mutable field is read and written under `lock`; the stream's continuation is Sendable.
    final class Mac: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        let count: Int
        let pendingEvery: Int
        let capabilities: [String]
        private let lock = NSLock()
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator
        private var calls: [(String, [String: Any])] = []
        /// `{ids}` reads still to refuse (a timeout on the link, as the phone sees it).
        var failIDReads = 0
        /// Chats whose ask is answered on the Mac right after its next pending-set read.
        var answerAfterPendingRead: [Int] = []
        private var answered: Set<Int> = []

        init(count: Int, pendingEvery: Int = 1000, capabilities: [String] = []) {
            self.count = count
            self.pendingEvery = pendingEvery
            self.capabilities = capabilities
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        static let epoch = 1_800_000_000_000.0

        /// Chat `i`'s summary: about 1.2 KB of text, as a busy chat's row carries (preview, prompt).
        static func row(_ i: Int, pending: Bool, updated: Double? = nil) -> String {
            let preview = String(repeating: "reply\(i % 97) ", count: 100)
            let prompt = String(repeating: "ask\(i % 89) ", count: 50)
            let stamp = updated ?? epoch - Double(i) * 1000
            return #"{"sessionId":"s\#(i)","name":"s\#(i)","title":"Chat \#(i)","titleSource":"generated","harness":"claude","#
                + #""cwd":"/Users/me/src/app\#(i % 13)","status":"idle","preview":"\#(preview)","lastPrompt":"\#(prompt)","#
                + #""pendingPermissions":\#(pending ? 1 : 0),"lastSeq":\#(i % 500 + 1),"updatedAt":\#(Int(stamp)),"#
                + #""lastTurn":{"status":"completed","turnId":"t\#(i)","endedAt":\#(Int(stamp))}}"#
        }

        func isPending(_ i: Int) -> Bool { (i + 1) % pendingEvery == 0 && !lock.withLock { answered.contains(i) } }

        func page(_ range: Range<Int>) -> String {
            let rows = range.clamped(to: 0..<count).map { Self.row($0, pending: isPending($0)) }.joined(separator: ",")
            let next = range.upperBound < count ? #""c\#(range.upperBound)""# : "null"
            return #"{"sessions":[\#(rows)],"nextCursor":\#(next)}"#
        }

        func index(_ id: String) -> Int? {
            guard id.hasPrefix("s"), let i = Int(id.dropFirst()), (0..<count).contains(i) else { return nil }
            return i
        }

        var methods: [String] { lock.withLock { calls.map(\.0) } }
        func calls(_ method: String) -> [[String: Any]] { lock.withLock { calls.filter { $0.0 == method }.map(\.1) } }

        func send(_ data: Data) async throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let rid = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            lock.withLock { calls.append((method, params)) }
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(rid),"result":\#(result)}"#.utf8) }
            let answer: Data
            switch method {
            case "initialize":
                let names = capabilities.map { #""\#($0)""# }.joined(separator: ",")
                answer = reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":[\#(names)]}}}"#)
            case "_acpmux/watch":
                let limit = (params["limit"] as? Int) ?? count
                answer = reply(page(0..<limit))
            case "_acpmux/sessions" where params["pendingOnly"] as? Bool == true:
                let rows = (0..<count).filter(isPending).map { Self.row($0, pending: true) }.joined(separator: ",")
                answer = reply(#"{"sessions":[\#(rows)]}"#)
                lock.withLock { answered.formUnion(answerAfterPendingRead) }
            case "_acpmux/sessions" where params["ids"] != nil && lock.withLock({
                guard failIDReads > 0 else { return false }
                failIDReads -= 1
                return true
            }):
                answer = Data(#"{"jsonrpc":"2.0","id":\#(rid),"error":{"code":-32603,"message":"busy"}}"#.utf8)
            case "_acpmux/sessions" where params["ids"] != nil:
                let ids = params["ids"] as? [String] ?? []
                let found = ids.compactMap(index).sorted()
                let rows = found.map { Self.row($0, pending: isPending($0)) }.joined(separator: ",")
                let missing = ids.filter { index($0) == nil }.map { #""\#($0)""# }.joined(separator: ",")
                answer = reply(#"{"sessions":[\#(rows)],"missing":[\#(missing)]}"#)
            case "_acpmux/sessions":
                let start = (params["cursor"] as? String).flatMap { Int($0.dropFirst()) } ?? 0
                let limit = (params["limit"] as? Int) ?? count
                answer = reply(page(start..<(start + limit)))
            case "_acpmux/info":
                if let i = (params["sessionId"] as? String).flatMap(index) {
                    answer = reply(Self.row(i, pending: isPending(i)))
                } else {
                    answer = Data(#"{"jsonrpc":"2.0","id":\#(rid),"error":{"code":-32602,"message":"no such session"}}"#.utf8)
                }
            case "_acpmux/events":
                answer = reply(#"{"events":[]}"#)
            default:
                answer = reply("{}")
            }
            continuation.yield(answer)
        }

        /// A notification from the Mac.
        func notify(_ method: String, _ params: String) {
            continuation.yield(Data(#"{"jsonrpc":"2.0","method":"\#(method)","params":\#(params)}"#.utf8))
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    /// Binds `hub` to `mac`, asks for older chats, and waits for the list read
    /// (``AcpmuxHub/restOfList``).
    static func load(_ hub: AcpmuxHub, _ mac: Mac) async {
        await hub.bind(mac)
        hub.readOlderChats()
        await hub.restOfList?.value
    }

    /// Waits for `done` (the hub's reads by id run in their own task). The bound counts only time
    /// the test process was awake (``AwakeDeadline``) and only ends a wait that would hang; the
    /// checks after it decide. It was 15 s of wall clock: on a busy runner the 600 changes of
    /// `lettingChatsGoIsNoChangeOfThem` were still arriving when it ran out (T38).
    static func waitUntil(_ done: () -> Bool) async {
        var deadline = AwakeDeadline(.seconds(60))
        while !done(), deadline.hasTimeLeft() {
            try? await Task.sleep(for: .milliseconds(10)) // test: the poll interval of a watchdog wait, not a timing
        }
    }

    /// The chats that wait on an ask among `count` chats, one in each `every`.
    static func pendingIDs(_ count: Int, every: Int = 1000) -> [String] {
        (0..<count).filter { ($0 + 1) % every == 0 }.map { "s\($0)" }
    }

    /// 10,000 chats: the hub holds at most the cap after the watch's first page and after the rest,
    /// keeps every chat that waits on an ask (most of them past the newest pages), and keeps the
    /// newest ones. A Mac without the pending and by-id reads is read to its end, the rows past the
    /// cap let go as they come.
    @Test func tenThousandChatsHoldAtMostTheCap() async throws {
        let mac = Mac(count: 10_000)
        let hub = AcpmuxHub()
        await hub.bind(mac)
        hub.readOlderChats()
        #expect(hub.isReady)
        #expect(hub.sessions.count <= Self.cap, "after the first page: \(hub.sessions.count) summaries held")
        await hub.restOfList?.value
        print("MEM-CAP held \(hub.sessions.count) of 10000 chats; requests \(mac.methods.count)")
        #expect(hub.sessions.count <= Self.cap, "after the rest: \(hub.sessions.count) of 10,000 summaries held, cap \(Self.cap)")
        for id in Self.pendingIDs(10_000) {
            #expect(hub.sessions[id] != nil, "\(id) waits on an ask and was let go")
        }
        #expect(hub.sessions["s0"] != nil && hub.sessions["s99"] != nil, "the newest chats were let go")
        #expect(!hub.listWhole, "the hub says it holds every chat while it holds \(hub.sessions.count) of 10,000")
    }

    #if os(iOS)
    /// A Cloud machine's hub is not capped: Cloud chats draws its list from every row it holds.
    @Test func aCloudMachinesHubHoldsEveryChat() async throws {
        let hub = CloudChatRelay.uncappedHub()
        await Self.load(hub, Mac(count: 2_000))
        #expect(hub.sessions.count == 2_000)
        #expect(hub.listWhole)
        #expect(hub.evictedCount == 0)
    }
    #endif

    /// Resident memory stays flat: holding the list of a Mac with 10,000 chats costs about what
    /// 1,000 do. Each run's growth is read with its hub alive, and every hub stays alive to the end,
    /// so no run reuses what another held; the smaller of two runs counts. Without the cap, the
    /// 9,000 more summaries held cost about 14 MB.
    ///
    /// It reads the process's footprint, so it runs only in a run of its own
    /// (`CMUX_KIT_MEASURED_ALONE=1`, the kit's serial pass in ci/steps.toml and
    /// cmux-next-ios-kit.yml): among the kit's other suites the smaller of two runs still counted
    /// what they allocated meanwhile (7.0 to 10.9 MB against its 6 MB bound on loaded runners, T38). The cap
    /// itself is `tenThousandChatsHoldAtMostTheCap`, which runs everywhere.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "reads the process footprint: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func residentMemoryStaysFlatFrom1000To10000Chats() async throws {
        var alive: [AcpmuxHub] = []
        var runs: [String] = []
        func held(_ count: Int) async -> (bytes: Int, rows: Int) {
            var least = Int.max
            var rows = 0
            for _ in 0..<2 {
                let before = Int(TickFootprint.bytes())
                let hub = AcpmuxHub()
                await Self.load(hub, Mac(count: count))
                let grew = Int(TickFootprint.bytes()) - before
                runs.append("\(count): +\(grew / 1024) KB")
                least = min(least, grew)
                rows = hub.sessions.count
                alive.append(hub)
            }
            return (least, rows)
        }
        let small = await held(1_000)
        let large = await held(10_000)
        for hub in alive { await hub.bind(nil) }
        let mb = { (bytes: Int) in String(format: "%.1f", Double(bytes) / 1_048_576) }
        print("MEM-CAP footprint 1000 chats: +\(mb(small.bytes)) MB (\(small.rows) held); 10000 chats: +\(mb(large.bytes)) MB "
            + "(\(large.rows) held); difference \(mb(large.bytes - small.bytes)) MB; runs \(runs.joined(separator: ", "))")
        #expect(large.rows <= Self.cap)
        #expect(large.bytes - small.bytes < 6 * 1_048_576,
                "10,000 chats grew the footprint \(mb(large.bytes - small.bytes)) MB more than 1,000 did")
    }
}
