import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// cmux#74478, Austin on his iPhone: "the iOS app takes very long to load a chat"; some chats
/// "never load: they show 'Connecting to cmux's MacBook Pro (3) (NIGHTLY)…' and hang forever".
///
/// Measured on the phone (cmux INTERNAL, 2026-12-04, the Mac at a load of 100+ with a 1.3 s round
/// trip on the link): a chat opened from a link took 34 s to draw. Its attach went out behind two
/// dozen other chats' attaches and a 500-row page of the chat list (9.6 s on its own), and before
/// that the hub had replaced its channel: a read unanswered for 6 s counted as stalled although the
/// Mac kept sending frames the whole time, and the probe that should have proved the channel alive
/// waited behind the same megabytes. Every chat then attached again on the new channel, the reads
/// were slow again, and a chat with nothing kept on the phone (one not opened lately, the "cold"
/// ones) showed "Connecting to <Mac>…" for as long as that went on.
///
/// Now a channel that keeps sending is never stalled, the chat on screen attaches first, and the
/// loading state reads the chat again on its own instead of spinning without end.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ChatOpenUnderLoadTests {
    /// A Mac's acpmux channel on a loaded Mac: `initialize` and the watch at once; a list page
    /// (`_acpmux/sessions`) after `listAfter` (nil: never), with a notice every `tick` meanwhile;
    /// each attach after `attachAfter`. Records the attaches in the order they were sent and the
    /// most that were in flight at once.
    final class LoadedMac: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        let listAfter: Duration?
        let attachAfter: Duration
        let tick: Duration
        let sessions: [String]
        private let lock = NSLock()
        private var attachOrder: [String] = []
        private var inFlight = 0
        private var mostInFlight = 0
        private var closed = false
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(sessions: [String] = ["s1"], listAfter: Duration? = .seconds(1), attachAfter: Duration = .milliseconds(150),
             tick: Duration = .milliseconds(100)) {
            self.sessions = sessions
            self.listAfter = listAfter
            self.attachAfter = attachAfter
            self.tick = tick
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        var attaches: [String] { lock.withLock { attachOrder } }
        var mostAttachesInFlight: Int { lock.withLock { mostInFlight } }

        private func notice() {
            continuation.yield(Data(#"{"jsonrpc":"2.0","method":"_acpmux/heartbeat_74478","params":{}}"#.utf8))
        }

        func send(_ data: Data) async throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            let continuation = continuation
            let reply: @Sendable (String) -> Void = { result in
                continuation.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8))
            }
            switch method {
            case "initialize": reply(#"{"protocolVersion":1}"#)
            case "_acpmux/watch":
                let rows = sessions.map { #"{"sessionId":"\#($0)","name":"\#($0)","harness":"codex","cwd":"/tmp","status":"idle"}"# }
                reply(#"{"sessions":[\#(rows.joined(separator: ","))]}"#)
            case "_acpmux/sessions":
                // Busy, not dead: notices keep coming while the page is built and written.
                let listAfter = listAfter
                let tick = tick
                Task {
                    let clock = ContinuousClock()
                    let due = listAfter.map { clock.now.advanced(by: $0) }
                    // Bounded: a channel a test never closed stops sending notices into the rest
                    // of the run (timing tests beside it share the main actor).
                    let end = clock.now.advanced(by: .seconds(15))
                    while !self.isClosed, clock.now < end {
                        if let due, clock.now >= due {
                            reply(#"{"sessions":[],"nextCursor":null}"#)
                            return
                        }
                        try? await Task.sleep(for: tick)
                        self.notice()
                    }
                }
            case "_acpmux/attach":
                let session = params["sessionId"] as? String ?? "?"
                lock.withLock {
                    attachOrder.append(session)
                    inFlight += 1
                    mostInFlight = max(mostInFlight, inFlight)
                }
                let attachAfter = attachAfter
                Task {
                    try? await Task.sleep(for: attachAfter)
                    self.lock.withLock { self.inFlight -= 1 }
                    reply(#"{"session":{"sessionId":"\#(session)","status":"idle","pending":[]},"lastSeq":0,"events":[],"hasMore":false}"#)
                }
            default: reply("{}")
            }
        }

        private var isClosed: Bool { lock.withLock { closed } }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async {
            lock.withLock { closed = true }
            continuation.finish()
        }
    }

    static func summary(_ id: String) -> AgentSessionSummary {
        AgentSessionSummary(id: id, name: id, harness: "codex", agentName: "Codex", cwd: "/tmp", workspaceTitle: "w", macName: "mini")
    }

    static func waitUntil(_ done: () -> Bool) async {
        while !done(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls the condition; the suite's time limit bounds it
        }
    }

    // MARK: A busy channel is not a stalled one

    /// The 9.6 s list page: the read takes longer than the stall bound while the Mac keeps
    /// sending. It is answered on the channel it was asked on, which is never replaced.
    @Test func aReadSlowerThanTheStallBoundOnABusyChannelKeepsTheChannel() async throws {
        let hub = AcpmuxHub()
        hub.stallAfter = .milliseconds(300)
        await hub.bind(LoadedMac(listAfter: .milliseconds(1200)))
        var stalls = 0
        hub.onStall = { stalls += 1 }
        let reply = try await hub.request("_acpmux/sessions", .object(["limit": .number(200)]), timeout: .seconds(10))
        #expect(reply["sessions"]?.arrayValue?.isEmpty == true)
        #expect(stalls == 0, "a channel that kept sending was replaced")
        await hub.bind(nil)
    }

    /// A read the Mac never answers on a channel that stays busy fails at its own deadline, and
    /// the channel every other chat reads on stays: a fresh one would ask the same slow Mac again.
    @Test func aReadThatTimesOutOnABusyChannelDoesNotReplaceIt() async throws {
        let hub = AcpmuxHub()
        hub.stallAfter = .milliseconds(300)
        let mac = LoadedMac(listAfter: nil)
        await hub.bind(mac)
        let first = try #require(hub.connection)
        var stalls = 0
        hub.onStall = { stalls += 1 }
        await #expect(throws: LinkError.self) {
            _ = try await hub.request("_acpmux/sessions", .object(["limit": .number(200)]), timeout: .seconds(1))
        }
        #expect(stalls == 0)
        #expect(hub.connection === first)
        await hub.bind(nil)
    }

    /// The watch that says so: quiet for a whole window is stalled; frames that keep coming are not.
    @Test func goesQuietOnlyAfterAWholeQuietWindow() async {
        let busy = LoadedMac(listAfter: nil, tick: .milliseconds(40))
        let connection = AcpmuxConnection(channel: busy, held: false)
        await connection.start()
        // Keeps a notice flowing for the whole test.
        let read = Task { try? await connection.request("_acpmux/sessions", .object([:]), timeout: .seconds(5)) }
        let watch = Task { await AcpmuxHub.goesQuiet(connection, for: .milliseconds(200), clock: ContinuousClock()) }
        try? await Task.sleep(for: .milliseconds(900))
        watch.cancel()
        #expect(await watch.value == false, "a channel that kept sending counted as stalled")
        read.cancel()
        await connection.close()

        let quiet = LoadedMac(listAfter: nil)
        let silent = AcpmuxConnection(channel: quiet, held: false)
        await silent.start()
        #expect(await AcpmuxHub.goesQuiet(silent, for: .milliseconds(100), clock: ContinuousClock()))
        await silent.close()
    }

    // MARK: The chat on screen attaches first

    /// Six chats kept by the phone and one on screen, as after a reconnect: the one on screen is
    /// asked for first, and the others go at most two at a time behind it.
    @Test func theChatOnScreenAttachesFirstAndTheOthersWaitTheirTurn() async {
        let ids = ["k1", "k2", "k3", "k4", "k5", "k6", "shown"]
        let hub = AcpmuxHub()
        var sources: [AcpmuxSessionSource] = []
        for id in ids {
            let source = hub.source(sessionID: id, summary: Self.summary(id))
            let onScreen = id == "shown"
            source.observeShown { onScreen }
            sources.append(source)
        }
        let mac = LoadedMac(sessions: ids, listAfter: .milliseconds(10))
        await hub.bind(mac)
        await Self.waitUntil { mac.attaches.count == ids.count && sources.allSatisfy { !$0.loadsHistory } }
        #expect(mac.attaches.first == "shown", "attach order: \(mac.attaches)")
        #expect(mac.mostAttachesInFlight <= AcpmuxAttachLane.backgroundLimit + 1)
        await hub.bind(nil)
    }

    // MARK: AcpmuxAttachLane

    @Test func laneLetsTwoBackgroundAttachesGoAndHoldsTheRest() async throws {
        let lane = AcpmuxAttachLane()
        let a = try #require(await lane.enter { false })
        let b = try #require(await lane.enter { false })
        let waiting = Task { @MainActor in await lane.enter { false } }
        await Self.waitUntil { lane.waitingCount == 1 }
        #expect(lane.running.background == AcpmuxAttachLane.backgroundLimit)
        lane.leave(a)
        let third = try #require(await waiting.value)
        #expect(third.foreground == false)
        lane.leave(b)
        lane.leave(third)
        #expect(lane.running.foreground == 0 && lane.running.background == 0)
    }

    @Test func laneHoldsBackgroundWhileAShownChatAttaches() async throws {
        let lane = AcpmuxAttachLane()
        let shown = try #require(await lane.enter { true })
        #expect(shown.foreground)
        let waiting = Task { @MainActor in await lane.enter { false } }
        await Self.waitUntil { lane.waitingCount == 1 }
        lane.leave(shown)
        let background = try #require(await waiting.value)
        #expect(background.foreground == false)
        lane.leave(background)
    }

    @MainActor final class OnScreen {
        var value = false
    }

    @Test func aWaitingChatThatComesOnScreenGoesAtOnce() async throws {
        let lane = AcpmuxAttachLane()
        let a = try #require(await lane.enter { false })
        let b = try #require(await lane.enter { false })
        let onScreen = OnScreen()
        let waiting = Task { @MainActor in await lane.enter { onScreen.value } }
        await Self.waitUntil { lane.waitingCount == 1 }
        onScreen.value = true
        lane.shownChanged()
        let opened = try #require(await waiting.value)
        #expect(opened.foreground)
        lane.leave(a)
        lane.leave(b)
        lane.leave(opened)
    }

    @Test func aCancelledWaiterLeavesTheLine() async throws {
        let lane = AcpmuxAttachLane()
        let a = try #require(await lane.enter { false })
        let b = try #require(await lane.enter { false })
        let waiting = Task { @MainActor in await lane.enter { false } }
        await Self.waitUntil { lane.waitingCount == 1 }
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(lane.waitingCount == 0)
        lane.leave(a)
        lane.leave(b)
    }

    // MARK: Never a spinner without end

    /// The loading state's automatic retry reaches the source.
    @Test func loadingRetryReachesTheSource() {
        final class Counting: AgentSessionSource {
            let summary = AgentSessionSummary(id: "c", name: "c", harness: "codex", agentName: "Codex", cwd: "/tmp", workspaceTitle: "w", macName: "mini")
            var retries = 0
            var loadsHistory: Bool { true }
            func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
            func send(_ intent: AgentClientIntent) {}
            func retryLoading() { retries += 1 }
        }
        let source = Counting()
        let store = AgentChatStore(source: source)
        store.retryLoading()
        #expect(source.retries == 1)
    }
}
