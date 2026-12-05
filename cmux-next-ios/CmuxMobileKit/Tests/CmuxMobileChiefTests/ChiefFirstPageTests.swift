import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Opening the Mac's Chief, up to its newest page, in fewer round trips. It took 5 on the phone's main
/// path, each sent after the reply before it: the coordinator's `conversation-list` (does Chief exist?),
/// the backend's own `conversation-list`, `subscribe`, `conversation-snapshot` tail 1, then the store's
/// first page (tail 50) beside the history sync's (tail 100). Over the tailnet each round trip is about
/// 57 ms. Now the id comes from the list the phone already read, and `subscribe` and the tail-1 state go
/// in one write (the daemon answers a connection's lines in order): 3. The store's first page stays a
/// read of its own, so a newest-page read after `.connected` is always fresh.
@Suite(.timeLimit(.minutes(1))) struct ChiefFirstPageTests {
    /// With the id given, nothing is read before the one write of `subscribe` and the state, and the
    /// store's first page is the next write.
    @MainActor @Test func withTheIdSubscribeAndTheStateGoInOneWriteThenTheFirstPage() async throws {
        let daemon = FakeDaemon()
        for n in 1...60 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let store = ConversationStore(backend: backend)
        store.start()
        try await waitUntil("the store's first page") { !store.messages.isEmpty }
        #expect(store.messages.count == ConversationStore.defaultPageSize)
        #expect(store.messages.last?.text == "message 60")
        #expect(channel.writes == [["subscribe", "conversation-snapshot"], ["conversation-snapshot"]])
        #expect(channel.tails == [1, ConversationStore.defaultPageSize])
        backend.close()
    }

    /// With no id given, the backend reads the list first: 2 writes before the first page, not 3.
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
