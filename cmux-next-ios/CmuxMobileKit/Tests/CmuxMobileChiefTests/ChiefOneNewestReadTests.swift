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
}
