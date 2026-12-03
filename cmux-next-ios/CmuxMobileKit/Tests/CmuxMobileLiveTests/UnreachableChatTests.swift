import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Leo 2026-11-30: "ok so it's "linked" but it doesnt have any of the most up to date things on gui
/// nor terminal nor anything really" / "it's just a refreshed thing that doesnt even serve up the
/// cache". The phone asked for a chat on a machine whose link was down; the Mac took about 5 s to
/// refuse it and held the channel's other requests behind it; the phone's 6 s stall watch replaced
/// the whole channel, every chat's load started over, and the new channel asked for the same chat
/// first, every 12 to 15 s. Now that one chat waits alone (and says why), the channel stays while
/// it is still delivering, and the next channel never asks first for a chat that just failed.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct UnreachableChatTests {
    static let summary = AgentSessionSummary(id: "s1", name: "Fix", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                             workspaceTitle: "w", macName: "mini", macID: "mac1", accountID: "acct")
    static let slowSummary = AgentSessionSummary(id: "slow", name: "Busy", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                                 workspaceTitle: "w", macName: "mini", macID: "mac1", accountID: "acct")
    static let goneSummary = AgentSessionSummary(id: "gone", name: "Elsewhere", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                                 workspaceTitle: "w", macName: "mini", macID: "mac1", accountID: "acct")

    /// A Mac's acpmux channel. `gone` is a chat whose machine is unreachable: its attach is refused
    /// as cmux-mobile-host's `unresolved_reply` refuses it. `trickle`: a list read is answered
    /// only after `trickleFor`, with a notification every 100 ms meanwhile (a busy channel).
    final class Mac: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        let trickleFor: Duration?
        /// `slow`'s attach is answered only after this (a chat whose lookup or page is slow).
        let slowFor: Duration
        private let lock = NSLock()
        private var asked: [(method: String, session: String?)] = []
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(trickleFor: Duration? = nil, slowFor: Duration = .zero) {
            self.trickleFor = trickleFor
            self.slowFor = slowFor
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        func attaches(_ session: String) -> Int {
            lock.withLock { asked.filter { $0.method == "_acpmux/attach" && $0.session == session }.count }
        }

        /// The sessions of the attaches asked, in the order they reached the Mac.
        var attachOrder: [String] {
            lock.withLock { asked.filter { $0.method == "_acpmux/attach" }.compactMap(\.session) }
        }

        func send(_ data: Data) async throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let params = object["params"] as? [String: Any]
            let session = params?["sessionId"] as? String
            lock.withLock { asked.append((method, session)) }
            let id = object["id"].map { "\($0)" } ?? "null"
            let continuation = continuation
            func reply(_ result: String) { continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)) }
            switch method {
            // A current Mac: it serves the sudo card's kinds, so the attach written with
            // `initialize` asks exactly what the chat's own read would, and its reply is read.
            case "initialize": reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":["elevation-cards-v1"]}}}"#)
            case "_acpmux/watch":
                reply(#"{"sessions":[{"sessionId":"s1","name":"s1","harness":"codex","cwd":"/tmp/w","status":"idle"},{"sessionId":"gone","name":"gone","harness":"codex","cwd":"/tmp/w","status":"idle"},{"sessionId":"slow","name":"slow","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)
            case "_acpmux/attach" where session == "gone":
                continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"the request was not sent","data":{"reason":"session_unreachable","sessionId":"gone","retryAfterMs":20000}}}"#.utf8))
            case "_acpmux/attach" where session == "slow":
                let answer = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"events":[],"lastSeq":0}}"#.utf8)
                let delay = slowFor
                Task {
                    try? await Task.sleep(for: delay)
                    continuation.yield(answer)
                }
            case "_acpmux/attach": reply(#"{"events":[],"lastSeq":0}"#)
            case "_acpmux/sessions" where trickleFor != nil:
                let until = ContinuousClock.now + (trickleFor ?? .zero)
                let answer = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"sessions":[],"nextCursor":null}}"#.utf8)
                Task {
                    while ContinuousClock.now < until {
                        continuation.yield(Data(#"{"jsonrpc":"2.0","method":"_acpmux/heartbeat","params":{}}"#.utf8))
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    continuation.yield(answer)
                }
            default: reply("{}")
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The Mac could not resolve one chat: that chat alone says why and waits (the Mac's
    /// `retryAfterMs` at least); the other chat loads; a new channel loads the other chat again
    /// and never asks for the unreachable one first.
    @Test func oneUnreachableChatFailsAloneAndIsNotAskedFirstOnTheNextChannel() async throws {
        let hub = AcpmuxHub()
        let good = hub.source(sessionID: "s1", summary: Self.summary)
        let gone = hub.source(sessionID: "gone", summary: Self.goneSummary)
        let goneStore = AgentChatStore(source: gone)
        let first = Mac()
        await hub.bind(first)
        await Self.waitUntil { !good.loadsHistory && first.attaches("gone") >= 1 && hub.unreachableLeft("gone") != nil }

        #expect(!good.loadsHistory, "the other chat loaded")
        #expect(first.attaches("gone") == 1, "a chat the Mac could not resolve is not asked again at once")
        let left = try #require(hub.unreachableLeft("gone"))
        #expect(left > .seconds(15), "the Mac's retryAfterMs (20 s) is honoured")
        await Self.waitUntil { goneStore.clientError != nil }
        #expect(goneStore.clientError == AcpmuxHub.unreachableCopy(.init(code: -32602, message: "", reason: "session_unreachable")))

        let second = Mac()
        await hub.bind(second)
        await Self.waitUntil { second.attaches("s1") >= 1 && !good.loadsHistory }
        try await Task.sleep(for: .milliseconds(200)) // test: room for a stray attach to show
        #expect(second.attaches("s1") >= 1)
        #expect(second.attaches("gone") == 0, "the next channel does not ask first for a chat that just failed")
        #expect(hub.isReady)
        withExtendedLifetime((good, gone, goneStore)) {}
    }

    /// On screen first (Leo 2026-11-30: "just because you have a link, the ui should probably update
    /// intelligently"): when the link comes up, the open chat's attach reaches the Mac before any
    /// chat off screen, and a slow chat and a refused one off screen neither hold it nor reset it.
    @Test func theOpenChatCatchesUpFirstAndOffScreenChatsNeverHoldIt() async throws {
        let hub = AcpmuxHub()
        let open = hub.source(sessionID: "s1", summary: Self.summary)
        let openStore = AgentChatStore(source: open)
        let slow = hub.source(sessionID: "slow", summary: Self.slowSummary)
        let gone = hub.source(sessionID: "gone", summary: Self.goneSummary)
        #expect(open.isOnScreen)
        #expect(!slow.isOnScreen && !gone.isOnScreen)
        var stalls = 0
        hub.onStall = { stalls += 1 }
        let mac = Mac(slowFor: .seconds(2))
        await hub.bind(mac)
        await Self.waitUntil { !open.loadsHistory }
        #expect(!open.loadsHistory, "the open chat caught up")
        #expect(mac.attachOrder.first == "s1", "the open chat's attach goes first: \(mac.attachOrder)")
        await Self.waitUntil { mac.attaches("slow") >= 1 && mac.attaches("gone") >= 1 && !slow.loadsHistory }
        #expect(mac.attaches("slow") >= 1 && mac.attaches("gone") == 1, "the chats off screen still catch up")
        #expect(!open.loadsHistory, "nothing off screen reset the open chat")
        #expect(stalls == 0, "nothing off screen replaced the channel")
        withExtendedLifetime((open, openStore, slow, gone)) {}
    }

    /// A chat opened while it waits its turn off screen catches up at once.
    @Test func aChatOpenedWhileWaitingOffScreenCatchesUpAtOnce() async throws {
        let hub = AcpmuxHub()
        let open = hub.source(sessionID: "slow", summary: Self.slowSummary)
        let openStore = AgentChatStore(source: open)
        let later = hub.source(sessionID: "s1", summary: Self.summary)
        let mac = Mac(slowFor: .seconds(2))
        await hub.bind(mac)
        // The on-screen chat is slow: the off-screen one waits its turn ...
        try await Task.sleep(for: .milliseconds(200))
        #expect(mac.attaches("s1") == 0)
        // ... until it is opened.
        let laterStore = AgentChatStore(source: later)
        await Self.waitUntil { !later.loadsHistory }
        #expect(mac.attaches("s1") >= 1)
        #expect(!later.loadsHistory)
        withExtendedLifetime((open, openStore, later, laterStore)) {}
    }

    /// A read slow behind a channel that keeps delivering is not a stall: the channel stays, and
    /// the read is answered on it. Before, the stall watch replaced the channel at `stallAfter`
    /// from the read's start, however much the channel was still carrying.
    @Test func aChannelStillDeliveringIsNotReplaced() async throws {
        let hub = AcpmuxHub()
        hub.stallAfter = .milliseconds(300)
        let mac = Mac(trickleFor: .milliseconds(1200))
        await hub.bind(mac)
        var stalls = 0
        hub.onStall = { stalls += 1; await hub.bind(Mac()) }
        let reply = try await hub.request("_acpmux/sessions", .object(["limit": .number(100)]), timeout: .seconds(5))
        #expect(reply["sessions"]?.arrayValue?.isEmpty == true)
        #expect(stalls == 0)
    }

    /// The backoff: 5 s doubling to 5 min, never under the Mac's `retryAfterMs`.
    @Test func unreachableBackoffDoublesAndHonoursTheMac() {
        #expect(AcpmuxHub.unreachableBackoff(failures: 1, retryAfterMs: nil) == .seconds(5))
        #expect(AcpmuxHub.unreachableBackoff(failures: 2, retryAfterMs: nil) == .seconds(10))
        #expect(AcpmuxHub.unreachableBackoff(failures: 1, retryAfterMs: 20000) == .seconds(20))
        #expect(AcpmuxHub.unreachableBackoff(failures: 30, retryAfterMs: nil) == .seconds(300))
    }

    /// Only the Mac's "could not resolve this chat" makes a chat unreachable; any other refusal
    /// is the chat's own answer.
    @Test func onlyAnUnresolvedSessionIsUnreachable() {
        typealias E = AcpmuxConnection.RPCError
        #expect(AcpmuxHub.unresolvable(E(code: -32602, message: "x", reason: "session_unreachable")) != nil)
        #expect(AcpmuxHub.unresolvable(E(code: -32602, message: "x", reason: "session_lookup_timed_out")) != nil)
        #expect(AcpmuxHub.unresolvable(E(code: -32602, message: "Session exposure could not be resolved", reason: nil)) != nil)
        #expect(AcpmuxHub.unresolvable(E(code: -32602, message: "x", reason: "trust.pending")) == nil)
        #expect(AcpmuxHub.unresolvable(E(code: -32000, message: "Session exposure could not be resolved", reason: nil)) == nil)
        #expect(AcpmuxHub.unresolvable(LinkError(code: "timeout", message: "x")) == nil)
    }
}
