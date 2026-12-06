import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Opening the Mac's Chief reads its newest Mac page (100 messages) once. The opening write already
/// carries that page (``ChiefFirstPageTests``); the history sync, which starts with the session, read
/// the same 100 messages again with its own `conversation-snapshot` tail 100, beside the opening
/// write on the same link: twice the bytes on the slowest part of opening a chat on cellular.
@Suite(.timeLimit(.minutes(1))) struct ChiefOneNewestReadTests {
    static func cache() -> ConversationTranscriptCache {
        ConversationTranscriptCache(directory: FileManager.default.temporaryDirectory
            .appending(path: "chief-one-newest-\(UUID().uuidString)"))
    }

    /// The session's store and its history sync both come from the opening write: one newest read,
    /// and the whole history is kept on the phone.
    @MainActor @Test func openingTheMacsChiefReadsItsNewestPageOnce() async throws {
        let daemon = FakeDaemon()
        for n in 1...60 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let cache = Self.cache()
        defer { cache.removeAll() }
        let session = ChiefSession(backend: ChiefOfflineBackend(), transcripts: cache)
        session.useTranscriptAccount("user_a")
        let sync = ChiefHistorySync()
        session.historySync = sync
        session.macID = "mac-A"
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        session.use(backend)
        try await waitUntil("the first page and the synced history") {
            session.store.hasLoadedNewest && sync.reports["mac:mac-A"] != nil
        }
        #expect(sync.reports["mac:mac-A"]?.range?.complete == true)
        #expect(sync.reports["mac:mac-A"]?.range?.oldestSeq == 1)
        #expect(channel.tails == [ChiefFirstPageTests.macPage])
        backend.close()
    }

    /// The sync takes the opening page once: its next newest read (a reconnect's sync) asks the Mac.
    @Test func theSyncTakesTheOpeningPageOnce() async throws {
        let daemon = FakeDaemon()
        for n in 1...3 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        var events = backend.events().makeAsyncIterator()
        backend.claimOpeningPageForSync()
        try await Self.connected(&events)
        let first = try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage)
        #expect(first.messages.map(\.text) == ["message 1", "message 2", "message 3"])
        #expect(first.hasMore == false)
        #expect(channel.tails == [ChiefFirstPageTests.macPage])
        let second = try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage)
        #expect(second.messages.count == 3)
        #expect(channel.tails == [ChiefFirstPageTests.macPage, ChiefFirstPageTests.macPage])
        backend.close()
    }

    /// A change that landed after the opening write makes its page old: the sync reads a fresh one.
    @Test func aChangeAfterTheOpeningSendsTheSyncToAFreshRead() async throws {
        let daemon = FakeDaemon()
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        var events = backend.events().makeAsyncIterator()
        backend.claimOpeningPageForSync()
        try await Self.connected(&events)
        daemon.queueChiefMessage("Done.", deliverOn: "conversation-typing")
        await backend.setTyping(true)
        arriving: while let event = await events.next() {
            if case .message(let message, _) = event, message.text == "Done." { break arriving }
        }
        let page = try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage)
        #expect(page.messages.map(\.text) == ["Done."])
        #expect(channel.tails == [ChiefFirstPageTests.macPage, ChiefFirstPageTests.macPage])
        backend.close()
    }

    /// A sync that starts after the opening (a later foreground's) claimed nothing: no page was kept for
    /// it, and it reads fresh.
    @Test func anUnclaimedOpeningPageIsNotKept() async throws {
        let daemon = FakeDaemon()
        daemon.queueChiefMessage("hello", deliverOn: "never")
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        var events = backend.events().makeAsyncIterator()
        try await Self.connected(&events)
        backend.claimOpeningPageForSync()
        let page = try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage)
        #expect(page.messages.map(\.text) == ["hello"])
        #expect(channel.tails == [ChiefFirstPageTests.macPage, ChiefFirstPageTests.macPage])
        backend.close()
    }

    /// An image in the newest page crosses the link once per open: the store's first page and the
    /// history sync decode the same page at once and share its read.
    @MainActor @Test func anImageInTheNewestPageIsReadOnce() async throws {
        let daemon = FakeDaemon()
        _ = daemon.seedChiefPhoto(Data(count: 64))
        for n in 1...3 { daemon.queueChiefMessage("message \(n)", deliverOn: "never") }
        let channel = WriteRecordingChannel(daemon: daemon)
        let cache = Self.cache()
        defer { cache.removeAll() }
        let session = ChiefSession(backend: ChiefOfflineBackend(), transcripts: cache)
        session.useTranscriptAccount("user_a")
        let sync = ChiefHistorySync()
        session.historySync = sync
        session.macID = "mac-A"
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        session.use(backend)
        try await waitUntil("the first page and the synced history") {
            session.store.hasLoadedNewest && sync.reports["mac:mac-A"] != nil
        }
        #expect(channel.writes.flatMap { $0 }.filter { $0 == "conversation-attachment-read" }.count == 1)
        #expect(channel.tails == [ChiefFirstPageTests.macPage])
        backend.close()
    }

    /// A sync replaced while it waits for the opening write (a reconnect's newer sync) stops at once and
    /// leaves the page to its successor; the gate counts openings, so one ending wakes nobody early.
    @Test func aCancelledWaitEndsAtOnceAndOpeningsAreCounted() async throws {
        let gate = ChiefOpeningRead()
        gate.begin()
        gate.begin()
        gate.end()
        #expect(gate.isOpening)
        let waiting = Task { await gate.wait() }
        waiting.cancel()
        await waiting.value
        #expect(gate.isOpening)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: WriteRecordingChannel(daemon: FakeDaemon())),
                                         conversationID: "conv_chief")
        backend.core.openingRead.begin()
        let sync = Task { try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage) }
        sync.cancel()
        await #expect(throws: CancellationError.self) { try await sync.value }
        backend.close()
    }

    /// With no session (a backend whose events nobody reads), the sync waits for nothing and reads.
    @Test func withNoSessionTheSyncReadsAtOnce() async throws {
        let daemon = FakeDaemon()
        daemon.queueChiefMessage("hello", deliverOn: "never")
        let channel = WriteRecordingChannel(daemon: daemon)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief")
        let page = try await backend.syncHistoryPage(beforeSeq: nil, limit: ChiefFirstPageTests.macPage)
        #expect(page.messages.map(\.text) == ["hello"])
        #expect(channel.writes == [["conversation-snapshot"]])
        backend.close()
    }

    static func connected(_ events: inout AsyncStream<ConversationBackendEvent>.AsyncIterator) async throws {
        while let event = await events.next() {
            switch event {
            case .connected: return
            case .disconnected(let reason): throw ConversationBackendError(code: -1, message: reason)
            default: continue
            }
        }
        throw ConversationBackendError(code: -1, message: "no session")
    }
}
