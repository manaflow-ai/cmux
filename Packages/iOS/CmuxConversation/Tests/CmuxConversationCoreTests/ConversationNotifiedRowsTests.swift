import Foundation
import Testing
@testable import CmuxConversationCore

/// Messages the phone has only from their notifications show under the transcript it keeps until the
/// service's own copies arrive (``ConversationStore/showNotified(_:)``): once each, never saved.
@MainActor
@Suite struct ConversationNotifiedRowsTests {
    private func row(_ id: String, _ text: String, at date: Date = .distantFuture, sender: String = "lc") -> ConversationMessage {
        ConversationMessage(id: "push:\(id)", seq: nil, clientMessageID: nil, senderID: sender, sentAt: date, text: text)
    }

    /// A store with the server's ten newest messages, its link gone.
    private func offlineStore() async throws -> (ConversationStore, ScriptedBackend) {
        let backend = ScriptedBackend(total: 10)
        let store = ConversationStore(backend: backend, pageSize: 20)
        store.start()
        backend.emit(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        backend.emit(.disconnected(reason: "link dropped"))
        try await waitUntil { store.connection == .reconnecting }
        return (store, backend)
    }

    @Test func aNotifiedMessageShowsUntilTheServersCopyReplacesIt() async throws {
        let (store, _) = try await offlineStore()
        defer { store.stop() }
        store.showNotified([row("a", "The build passed.")])
        #expect(store.messages.last?.id == "push:a")
        #expect(store.unreadCount == 0, "it is not counted: the server's copy is")

        // The new link's history has it, in Markdown.
        let new = ScriptedBackend(total: 11)
        new.setHistoryMessage(ConversationMessage(id: "m11", seq: 11, clientMessageID: nil, senderID: "lc", sentAt: Date(), text: "The **build** passed."))
        store.rebind(to: new)
        #expect(store.messages.last?.id == "push:a", "it stays while the link comes up")
        new.emit(.connected(info: new.info, meID: "me", lagged: false))
        try await waitUntil { store.message(id: "m11") != nil }
        #expect(store.message(id: "push:a") == nil)
        #expect(store.messages.compactMap(\.seq) == Array(1...11))
        #expect(store.messages.count == 11)
    }

    /// The transcript already has it (the wake read it, or it came live before its notification).
    @Test func aMessageAlreadyHereIsNotShownAgain() async throws {
        let (store, backend) = try await offlineStore()
        defer { store.stop() }
        backend.emit(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.connection == .connected }
        backend.emit(.message(ConversationMessage(id: "m11", seq: 11, clientMessageID: nil, senderID: "lc", sentAt: Date(timeIntervalSince1970: 5_000),
                                                  text: "Done: `main` is green."), eventSeq: 1))
        try await waitUntil { store.message(id: "m11") != nil }
        store.showNotified([
            row("same", "Done: main is green.", at: Date(timeIntervalSince1970: 5_030)),
            row("older", "Something from before", at: Date(timeIntervalSince1970: 4_000)),
        ])
        #expect(store.messages.last?.id == "m11")
        #expect(!store.messages.contains { $0.id.hasPrefix("push:") })
    }

    /// The sender said the same thing again: the second one is a message of its own.
    @Test func theSameWordsSaidAgainShow() async throws {
        let (store, backend) = try await offlineStore()
        defer { store.stop() }
        backend.emit(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.connection == .connected }
        backend.emit(.message(ConversationMessage(id: "m11", seq: 11, clientMessageID: nil, senderID: "lc", sentAt: Date(timeIntervalSince1970: 5_000),
                                                  text: "Done."), eventSeq: 1))
        try await waitUntil { store.message(id: "m11") != nil }
        store.showNotified([
            row("first", "Done.", at: Date(timeIntervalSince1970: 5_010)),
            row("second", "Done.", at: Date(timeIntervalSince1970: 5_060)),
            row("third", "Done.", at: Date(timeIntervalSince1970: 9_000)),
        ])
        #expect(store.messages.suffix(3).map(\.id) == ["m11", "push:second", "push:third"])
    }

    /// The link was alive after all: each live copy takes its own row's place.
    @Test func aLiveCopyReplacesItsRow() async throws {
        let (store, backend) = try await offlineStore()
        defer { store.stop() }
        store.showNotified([row("a", "First thing"), row("b", "Second thing")])
        #expect(store.messages.suffix(2).map(\.id) == ["push:a", "push:b"])
        backend.emit(.message(ConversationMessage(id: "m11", seq: 11, clientMessageID: nil, senderID: "lc", sentAt: Date(), text: "First thing"), eventSeq: 1))
        try await waitUntil { store.message(id: "m11") != nil }
        #expect(store.messages.suffix(2).map(\.id) == ["m11", "push:b"])
    }

    /// Before the kept transcript is read there is nothing to go under: the rows wait for it. They
    /// are never kept themselves, and a reply never quotes one (the service knows no such id).
    @Test func rowsWaitForTheKeptTranscriptAndAreNeverKept() async throws {
        let cache = ConversationTranscriptCache(directory: FileManager.default.temporaryDirectory
            .appending(path: "notified-\(UUID().uuidString)"))
        defer { cache.removeAll() }
        let backend = ScriptedBackend(total: 5)
        let first = ConversationStore(backend: backend, pageSize: 20)
        first.useTranscriptCache(cache, key: "k")
        first.start()
        backend.emit(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { cache.cached("k")?.messages.count == 5 }
        first.stop()
        await cache.flushed()

        let relaunched = ConversationTranscriptCache(directory: cache.directory)
        let store = ConversationStore(backend: ScriptedBackend(total: 5), pageSize: 20)
        store.showNotified([row("a", "The build passed.")])
        #expect(store.messages.isEmpty)
        store.useTranscriptCache(relaunched, key: "k")
        try await waitUntil { store.isShowingKeptTranscript }
        #expect(store.messages.last?.id == "push:a")
        #expect(store.messages.count == 6)
        store.saveTranscript()
        await relaunched.flushed()
        #expect(await relaunched.storedCount("k") == 5)
        _ = store.send(text: "What failed?", replyToID: "push:a")
        #expect(store.messages.last?.text == "What failed?")
        #expect(store.messages.last?.replyToID == nil)
    }
}
