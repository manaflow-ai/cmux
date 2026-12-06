import Foundation
import Testing
@testable import CmuxConversationCore

/// A backend that reads the newest page while its session starts (the Mac's Chief: `subscribe` and the
/// newest page in one write) hands it to the store's first load, so the first page costs no round trip
/// of its own. Every other newest read, a reconnect's included, asks the backend.
@MainActor
@Suite struct ConversationOpeningPageTests {
    @Test func theFirstLoadTakesTheOpeningPageAndReadsNoHistory() async throws {
        let backend = OpeningPageBackend(total: 200)
        backend.opening = ConversationHistoryPage(messages: (151...200).map { backend.scripted.makeMessage(seq: $0, sender: "lc") },
                                                  hasMore: true)
        let store = ConversationStore(backend: backend)
        store.apply(.connected(info: backend.scripted.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        #expect(store.messages.compactMap(\.seq) == Array(151...200))
        #expect(store.older == .idle)
        #expect(backend.scripted.historyCount == 0)
        #expect(backend.asked == [ConversationStore.defaultPageSize])
    }

    @Test func withNoOpeningPageTheFirstLoadReadsHistory() async throws {
        let backend = OpeningPageBackend(total: 200)
        let store = ConversationStore(backend: backend)
        store.apply(.connected(info: backend.scripted.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        #expect(store.messages.compactMap(\.seq) == Array(151...200))
        #expect(backend.scripted.historyCount == 1)
    }

    /// A reconnect that lost events refreshes from the backend, never from a page read earlier.
    @Test func aLaggedReconnectReadsHistory() async throws {
        let backend = OpeningPageBackend(total: 200)
        backend.opening = ConversationHistoryPage(messages: (151...200).map { backend.scripted.makeMessage(seq: $0, sender: "lc") },
                                                  hasMore: true)
        let store = ConversationStore(backend: backend)
        store.apply(.connected(info: backend.scripted.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        backend.opening = ConversationHistoryPage(messages: [], hasMore: false)
        store.apply(.connected(info: backend.scripted.info, meID: "me", lagged: true))
        try await waitUntil { backend.scripted.historyCount >= 1 }
        #expect(backend.asked == [ConversationStore.defaultPageSize])
    }
}

/// ``ScriptedBackend`` with an opening page: `takeOpeningPage` hands `opening` out once.
final class OpeningPageBackend: ConversationOpeningPageBackend, @unchecked Sendable {
    let scripted: ScriptedBackend
    private let lock = NSLock()
    private var _opening: ConversationHistoryPage?
    private var _asked: [Int] = []

    init(total: Int) { scripted = ScriptedBackend(total: total) }

    var opening: ConversationHistoryPage? { get { lock.withLock { _opening } } set { lock.withLock { _opening = newValue } } }
    /// Each `takeOpeningPage` limit, in order.
    var asked: [Int] { lock.withLock { _asked } }

    func takeOpeningPage(limit: Int) async -> ConversationHistoryPage? {
        lock.withLock {
            _asked.append(limit)
            defer { _opening = nil }
            return _opening
        }
    }

    func events() -> AsyncStream<ConversationBackendEvent> { scripted.events() }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        try await scripted.history(beforeSeq: beforeSeq, limit: limit)
    }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { try await scripted.send(draft) }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
        try await scripted.react(messageID: messageID, reaction: reaction)
    }
    func edit(messageID: String, text: String) async throws -> ConversationMessage {
        try await scripted.edit(messageID: messageID, text: text)
    }
    func unsend(messageID: String) async throws -> ConversationMessage { try await scripted.unsend(messageID: messageID) }
    func setTyping(_ isTyping: Bool) async { await scripted.setTyping(isTyping) }
    func markRead(upToSeq: Int) async { await scripted.markRead(upToSeq: upToSeq) }
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        try await scripted.uploadImage(data, mimeType: mimeType)
    }
    func close() { scripted.close() }
    func linkPreview(for url: URL) async throws -> ConversationLinkPreview? { try await scripted.linkPreview(for: url) }
    func votePoll(messageID: String, optionID: String, selected: Bool) async throws -> ConversationMessage {
        try await scripted.votePoll(messageID: messageID, optionID: optionID, selected: selected)
    }
    func addPollOption(messageID: String, text: String) async throws -> ConversationMessage {
        try await scripted.addPollOption(messageID: messageID, text: text)
    }
}
