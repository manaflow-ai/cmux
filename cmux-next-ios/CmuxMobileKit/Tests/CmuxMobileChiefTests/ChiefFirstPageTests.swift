import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Opening the Mac's Chief, up to its newest page, in as few round trips as the `chief` channel allows.
/// It took 5 on the phone's main path, each sent after the reply before it: the coordinator's
/// `conversation-list` (does Chief exist?), the backend's own `conversation-list`, `subscribe`,
/// `conversation-snapshot` tail 1, then the store's first page (tail 50) beside the history sync's
/// (tail 100). #75037 made it 3: the id comes from the list the phone already read, and `subscribe` and
/// the state go in one write. Now 2: that write reads the newest Mac page, and the store takes its first
/// page from it (``ConversationOpeningPageBackend``). A direct `history` read stays a fresh read, so a
/// read right after connect still sees a change whose event has not landed yet.
@Suite(.timeLimit(.minutes(1))) struct ChiefFirstPageTests {
    /// `ConversationStore.macPageSize` and `defaultPageSize`, which are main-actor isolated: the tests
    /// that read the backend do it off the main actor, as the phone does.
    static let macPage = 100
    static let storePage = 50

    @MainActor @Test func thePageSizesAreTheStores() {
        #expect(Self.macPage == ConversationStore.macPageSize)
        #expect(Self.storePage == ConversationStore.defaultPageSize)
        #expect(ChiefDaemonBackend.Core.openingPageSize == Self.macPage)
    }

    /// With the id given, the store's first page comes from the one write of `subscribe` and the
    /// newest page: nothing else is written before it shows.
    @MainActor @Test func withTheIdTheStoresFirstPageComesFromTheOpeningWrite() async throws {
        let daemon = FakeDaemon()
        for n in 1...60 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let store = ConversationStore(backend: backend)
        store.start()
        try await waitUntil("the store's first page") { !store.messages.isEmpty }
        #expect(store.messages.count == ConversationStore.defaultPageSize)
        #expect(store.messages.last?.text == "message 60")
        #expect(channel.writes == [["subscribe", "conversation-snapshot"]])
        #expect(channel.tails == [Self.macPage])
        backend.close()
    }

    /// The opening page goes only to the store's first load and the history sync's first read
    /// (``ChiefOneNewestReadTests``): a direct read after connect (a resync) asks the Mac, so it sees a
    /// change whose event has not landed yet.
    @Test func aDirectNewestReadAfterConnectStaysFresh() async throws {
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
        // Chief posts; its event waits until a later command.
        daemon.queueChiefMessage("Done.", deliverOn: "conversation-typing")
        let page = try await backend.history(beforeSeq: nil, limit: Self.storePage)
        #expect(page.messages.map(\.text) == ["Done."])
        #expect(channel.writes.last == ["conversation-snapshot"])
        backend.close()
    }

    /// A refused opening page (too big for its deadline on a slow link, say) is no failed session: the
    /// backend connects from the tail-1 state, and the store reads its own page.
    @MainActor @Test func aRefusedOpeningPageStillConnectsAndTheStoreReadsItsPage() async throws {
        let daemon = FakeDaemon()
        for n in 1...60 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon, refuses: { $0["tail"] as? Int == Self.macPage })
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let store = ConversationStore(backend: backend)
        store.start()
        try await waitUntil("the store's first page") { !store.messages.isEmpty }
        #expect(store.messages.count == ConversationStore.defaultPageSize)
        #expect(store.messages.last?.text == "message 60")
        #expect(channel.tails == [Self.macPage, 1, Self.storePage])
        backend.close()
    }

    /// A change that lands while the opening page decodes (its attachment reads await, and the backend
    /// routes events meanwhile) makes the page old: the store reads a fresh one instead.
    @MainActor @Test func aChangeWhileTheOpeningPageDecodesSendsTheStoreToAFreshRead() async throws {
        let daemon = FakeDaemon()
        // Two chunks: the event comes with the first chunk's reply, and is routed before the second's.
        _ = daemon.seedChiefPhoto(Data(count: ChiefDaemonBackend.Core.chunkBytes + 16))
        let queued = BenchFlag()
        let channel = WriteRecordingChannel(daemon: daemon, before: { cmd in
            if cmd == "conversation-attachment-read", queued.set() {
                daemon.queueChiefMessage("Done.", deliverOn: "conversation-attachment-read")
            }
        })
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let store = ConversationStore(backend: backend)
        store.start()
        try await waitUntil("the fresh page") { store.messages.last?.text == "Done." && store.hasLoadedNewest }
        #expect(channel.tails == [Self.macPage, Self.storePage])
        #expect(store.messages.count == 2)
        backend.close()
    }

    /// With no id given, the backend reads the list first: 2 writes before the first page.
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
        #expect(channel.writes == [["conversation-list"], ["subscribe", "conversation-snapshot"]])
        backend.close()
    }
}

/// A `chief` channel in front of ``FakeDaemon`` that records each write's commands: one write is one
/// round trip, since nothing in it waits for a reply.
final class WriteRecordingChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    var closedBy: LinkError? { nil }
    private let daemon: FakeDaemon
    /// A request this answers with a refusal instead of the daemon's reply.
    private let refuses: (@Sendable ([String: Any]) -> Bool)?
    /// Called with each request's command before the daemon answers it.
    private let before: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var recordedWrites: [[String]] = []
    private var recordedTails: [Int] = []
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(daemon: FakeDaemon, refuses: (@Sendable ([String: Any]) -> Bool)? = nil,
         before: (@Sendable (String) -> Void)? = nil) {
        self.daemon = daemon
        self.refuses = refuses
        self.before = before
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    /// Each write's commands, in order.
    var writes: [[String]] { lock.withLock { recordedWrites } }
    /// The `tail` of each `conversation-snapshot`, in order.
    var tails: [Int] { lock.withLock { recordedTails } }

    func send(_ data: Data) async throws {
        let lines = data.split(separator: 0x0A).map { Data($0) }
        let objects = lines.map { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] ?? [:] }
        lock.withLock {
            recordedWrites.append(objects.map { $0["cmd"] as? String ?? "" })
            recordedTails += objects.filter { $0["cmd"] as? String == "conversation-snapshot" }.compactMap { $0["tail"] as? Int }
        }
        for (line, object) in zip(lines, objects) {
            before?(object["cmd"] as? String ?? "")
            if let refuses, refuses(object), let id = object["id"] as? String {
                continuation.yield(daemon.line(["id": id, "ok": false, "error": ["error_code": "refused", "message": "refused"]]))
                continue
            }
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
