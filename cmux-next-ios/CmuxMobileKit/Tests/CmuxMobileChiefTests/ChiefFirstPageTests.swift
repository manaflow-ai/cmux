import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Opening the Mac's Chief, up to its newest page, in as few round trips as the `chief` channel allows.
/// It took 5 on the phone's main path, each sent after the reply before it: the coordinator's
/// `conversation-list` (does Chief exist?), the backend's own `conversation-list`, `subscribe`,
/// `conversation-snapshot` tail 1, then the store's first page (`conversation-snapshot` tail 50) beside
/// the history sync's (tail 100). Over the tailnet each round trip is about 57 ms.
/// Now the id comes from the list the phone already read, and `subscribe` and the newest page go in one
/// write: the daemon answers a connection's lines in order. That page serves both newest-page reads that
/// follow `.connected`: the store's first page (its default page size, as `ChiefSession` builds it) and
/// ``ChiefHistorySync``'s first page (a Mac page).
@Suite(.timeLimit(.minutes(1))) struct ChiefFirstPageTests {
    /// `ConversationStore.macPageSize`, which is main-actor isolated: these tests read the backend
    /// off the main actor, as the phone does.
    static let macPage = 100

    @MainActor @Test func theOpeningPageIsAMacPage() {
        #expect(Self.macPage == ConversationStore.macPageSize)
        #expect(ChiefDaemonBackend.Core.firstPage == Self.macPage)
    }

    @MainActor @Test func theStoreAndTheHistorySyncReadTheirFirstPagesFromTheOpeningWrite() async throws {
        let daemon = FakeDaemon()
        for n in 1...60 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let store = ConversationStore(backend: backend)
        store.start()
        try await waitUntil("the store's first page") { !store.messages.isEmpty }
        #expect(store.messages.count == ConversationStore.defaultPageSize)
        #expect(store.messages.last?.text == "message 60")
        let synced = try await backend.history(beforeSeq: nil, limit: Self.macPage)
        #expect(synced.messages.count == 60)
        #expect(!synced.hasMore)
        #expect(channel.writes == [["subscribe", "conversation-snapshot"]])
        #expect(channel.tails == [Self.macPage])
        backend.close()
    }

    /// With no id given, the backend reads the list first: 2 writes, not 4.
    @Test func withoutAnIdTheListComesFirstThenOneWrite() async throws {
        let daemon = FakeDaemon()
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel))
        var events = backend.events().makeAsyncIterator()
        connecting: while let event = await events.next() {
            switch event {
            case .connected: break connecting
            case .disconnected(let reason): throw ConversationBackendError(code: -1, message: reason)
            default: continue
            }
        }
        _ = try await backend.history(beforeSeq: nil, limit: Self.macPage)
        #expect(channel.writes == [["conversation-list"], ["subscribe", "conversation-snapshot"]])
        backend.close()
    }

    /// A change that lands after that page (here Chief's reply) makes it old: the first page is read
    /// again, so the store never takes a page older than an event it already applied.
    @Test func aChangeAfterTheOpeningPageMakesTheFirstPageAFreshRead() async throws {
        let daemon = FakeDaemon()
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        var events = backend.events().makeAsyncIterator()
        connecting: while let event = await events.next() {
            switch event {
            case .connected: break connecting
            case .disconnected(let reason): throw ConversationBackendError(code: -1, message: reason)
            default: continue
            }
        }
        // Chief posts after the opening page: in the daemon's store, and as an event on the channel.
        daemon.queueChiefMessage("the nightly is green", deliverOn: "never")
        channel.push(["event": "conversation-changed", "conversation": "conv_chief", "rev": 1, "transaction": NSNull(),
                      "change": ["kind": "message", "message": [
                          "id": "msg_1", "conversation": "conv_chief", "seq": 1, "client_msg_id": "chief-1", "author": "agent_mux",
                          "parts": [["type": "text", "text": "the nightly is green"]], "created_at": "2026-10-12T09:41:07.000Z",
                          "reactions": [],
                      ]]])
        while let event = await events.next() {
            if case .message = event { break }
        }
        let page = try await backend.history(beforeSeq: nil, limit: Self.macPage)
        #expect(page.messages.map(\.id) == ["msg_1"])
        #expect(channel.writes.last == ["conversation-snapshot"])
        backend.close()
    }
}

/// A `chief` channel in front of ``FakeDaemon`` that records each write's commands: one write is one
/// round trip, since nothing in it waits for a reply.
final class WriteRecordingChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    var closedBy: LinkError? { nil }
    private let daemon: FakeDaemon
    private let lock = NSLock()
    private var recordedWrites: [[String]] = []
    private var recordedTails: [Int] = []
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(daemon: FakeDaemon) {
        self.daemon = daemon
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    /// Each write's commands, in order.
    var writes: [[String]] { lock.withLock { recordedWrites } }
    /// The `tail` of each `conversation-snapshot`, in order.
    var tails: [Int] { lock.withLock { recordedTails } }

    /// An event line from the Mac, not a reply.
    func push(_ event: [String: Any]) {
        continuation.yield(daemon.line(event))
    }

    func send(_ data: Data) async throws {
        let lines = data.split(separator: 0x0A).map { Data($0) }
        let objects = lines.map { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] ?? [:] }
        lock.withLock {
            recordedWrites.append(objects.map { $0["cmd"] as? String ?? "" })
            recordedTails += objects.filter { $0["cmd"] as? String == "conversation-snapshot" }.compactMap { $0["tail"] as? Int }
        }
        for line in lines {
            for reply in daemon.respond(line + Data([0x0A])) { continuation.yield(reply) }
        }
    }

    func receive() async throws -> Data? {
        await iterator.next()
    }

    func close(code: String, reason: String) async {
        continuation.finish()
    }
}
