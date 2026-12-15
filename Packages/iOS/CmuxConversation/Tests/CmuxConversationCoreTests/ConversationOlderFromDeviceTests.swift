import Foundation
import Testing
@testable import CmuxConversationCore

/// The page above the window comes from the device's history when the device holds it, and is
/// read ahead of the reader. Before, every older page waited for the server (about a second)
/// although a synced conversation's whole history was already on the phone, so the transcript
/// asked four screens ahead and the page landed there: the content grew while the reader was
/// still three quarters of the way up, and the scroll indicator jumped (Aziz, 2026-12-12).
@MainActor
@Suite(.serialized) struct ConversationOlderFromDeviceTests {
    static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "older-device-\(UUID().uuidString)")
    }

    static func fetch(_ backend: ScriptedBackend) -> @Sendable (Int?, Int) async throws -> ConversationHistoryPage {
        { try await backend.history(beforeSeq: $0, limit: $1) }
    }

    /// A store showing the newest 50 of `total` messages; with `synced`, the device holds the
    /// whole history (the sync ran before the conversation opened).
    private func store(total: Int = 400, synced: Bool, cache: ConversationTranscriptCache? = nil) async throws -> (ConversationStore, ScriptedBackend) {
        let backend = ScriptedBackend(total: total)
        if synced, let cache { _ = try await cache.sync("k", pageSize: 100, fetch: Self.fetch(backend)) }
        let store = ConversationStore(backend: backend, pageSize: 50)
        if let cache { store.useTranscriptCache(cache, key: "k") }
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        #expect(store.messages.compactMap(\.seq) == Array((total - 49)...total))
        return (store, backend)
    }

    private func edited(_ backend: ScriptedBackend, seq: Int, text: String) -> ConversationMessage {
        var message = backend.makeMessage(seq: seq, sender: "lc")
        message.text = text
        message.editedAt = Date(timeIntervalSince1970: 1_000_000)
        message.editCount = 1
        return message
    }

    // MARK: From the device

    @Test func anOlderPageLandsFromTheDeviceWithNoWaitForTheServer() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(synced: true, cache: cache)
        // The server does not answer: before, the page waited for it.
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        #expect(changes.contains(.prepended))
        #expect(store.older == .idle)
        gate.open()
    }

    @Test func everyPageDownToTheFirstMessageComesFromTheDevice() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, _) = try await store(total: 170, synced: true, cache: cache)
        for expected in [100, 150, 170] {
            store.loadOlder()
            try await waitUntil { store.messages.count == expected }
        }
        #expect(store.messages.compactMap(\.seq) == Array(1...170))
        // The device holds the first message: there is no page above it.
        #expect(store.older == .exhausted)
    }

    @Test func aPageTheDeviceDoesNotHoldComesFromTheServer() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        // No sync: the device holds only what the store's window saved.
        let (store, backend) = try await store(synced: false, cache: cache)
        let asked = backend.historyCount
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        #expect(backend.historyCount == asked + 1)
    }

    @Test func theDeviceAnswersOnlyForTheStretchItHoldsWithoutAGap() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let backend = ScriptedBackend(total: 400)
        _ = try await cache.sync("k", pageSize: 100, fetch: Self.fetch(backend))
        let page = try #require(await cache.olderStored("k", beforeSeq: 351, limit: 50))
        #expect(page.messages.compactMap(\.seq) == Array(301...350))
        #expect(page.hasMore)
        let first = try #require(await cache.olderStored("k", beforeSeq: 31, limit: 50))
        #expect(first.messages.compactMap(\.seq) == Array(1...30))
        #expect(!first.hasMore)
        // Nothing below the first message, nothing past the newest one stored, no other key.
        #expect(await cache.olderStored("k", beforeSeq: 1, limit: 50) == nil)
        #expect(await cache.olderStored("k", beforeSeq: 402, limit: 50) == nil)
        #expect(await cache.olderStored("other", beforeSeq: 351, limit: 50) == nil)
    }

    // MARK: The server's copy follows

    @Test func anEditMadeWhileThePhoneWasAwayShowsOnceTheServerAnswers() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(synced: true, cache: cache)
        // Edited on the server after the sync: the device still holds the first text.
        backend.setHistoryMessage(edited(backend, seq: 320, text: "edited while away"))
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(store.message(id: "m320")?.text == "message 320")
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        gate.open()
        try await waitUntil { store.message(id: "m320")?.text == "edited while away" }
        // One update in place, no row added, and nothing else of the page touched.
        #expect(changes.filter { $0 == .live(insertedRowIDs: [], sentByMe: false) }.count == 1)
        #expect(!changes.contains(.prepended))
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        #expect(store.message(id: "m321")?.text == "message 321")
        // The device's history has the server's copy now.
        try await waitUntil(timeout: .seconds(5)) { store.messages.count == 100 }
        store.saveTranscript()
        let stored = try #require(await cache.olderStored("k", beforeSeq: 351, limit: 50))
        #expect(stored.messages.first { $0.id == "m320" }?.text == "edited while away")
    }

    @Test func aPageTheServerHasUnchangedChangesNothing() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(synced: true, cache: cache)
        let asked = backend.historyCount
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        // The server's copy of the page was read behind it.
        try await waitUntil { backend.historyCount == asked + 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!changes.contains { if case .live = $0 { return true } else { return false } })
    }

    /// The device's history keeps no bytes (`ConversationHistoryDatabase.stored`), so a video
    /// lands from it without its poster and the server's copy of the page is what brings it.
    /// Before, that copy was dropped because nothing the history stores differed, and the
    /// video kept its placeholder (kit test `ChiefDevicePageRefreshTests`, 2026-12-14: five
    /// videos a page, no poster shown).
    @Test func aPosterTheServersCopyBringsShowsThoughNothingStoredDiffers() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let backend = ScriptedBackend(total: 400)
        let poster = Data(repeating: 7, count: 64), picture = Data(repeating: 9, count: 64)
        var video = backend.makeMessage(seq: 320, sender: "lc")
        video.attachments = [ConversationAttachment(
            id: "v", kind: .video, width: 1280, height: 720, url: nil,
            video: ConversationVideoInfo(durationMs: 3_000, width: 1280, height: 720, poster: poster)
        )]
        var photo = backend.makeMessage(seq: 321, sender: "lc")
        photo.attachments = [ConversationAttachment(id: "p", kind: .image, width: 4, height: 3, url: nil)]
        photo.attachments[0].localData = picture
        backend.setHistoryMessage(video)
        backend.setHistoryMessage(photo)
        _ = try await cache.sync("k", pageSize: 100, fetch: Self.fetch(backend))
        let store = ConversationStore(backend: backend, pageSize: 50)
        store.useTranscriptCache(cache, key: "k")
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        // From the device: the messages, no bytes.
        #expect(store.message(id: "m320")?.attachments.first?.video != nil)
        #expect(store.message(id: "m320")?.attachments.first?.video?.poster == nil)
        #expect(store.message(id: "m321")?.attachments.first?.localData == nil)
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        gate.open()
        try await waitUntil { store.message(id: "m320")?.attachments.first?.video?.poster == poster }
        #expect(store.message(id: "m321")?.attachments.first?.localData == picture)
        // One update for the page, no row added.
        #expect(changes.filter { $0 == .live(insertedRowIDs: [], sentByMe: false) }.count == 1)
        #expect(!changes.contains(.prepended))
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
    }

    @Test func aChangeMadeHereSinceThePageLandedBeatsTheServersCopy() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(synced: true, cache: cache)
        backend.setHistoryMessage(edited(backend, seq: 320, text: "the server's older edit"))
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        let asked = backend.historyCount
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        try await waitUntil { backend.historyCount == asked + 1 }
        // A live edit arrives while the server's copy of the page is on its way.
        store.apply(.message(edited(backend, seq: 320, text: "the live edit"), eventSeq: 1))
        #expect(store.message(id: "m320")?.text == "the live edit")
        gate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.message(id: "m320")?.text == "the live edit")
    }

    // MARK: Read ahead

    @Test func aPageReadAheadChangesNothingUntilItLands() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        store.prefetchOlder()
        // Every scroll tick asks: one read.
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        try await Task.sleep(for: .milliseconds(50))
        store.prefetchOlder()
        #expect(store.messages.count == 50)
        #expect(store.older == .idle)
        #expect(changes.isEmpty)
        // It lands with no other request.
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        #expect(backend.historyCount == asked + 1)
    }

    @Test func aPageAskedForWhileItIsReadAheadWaitsForThatRead() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        store.loadOlder()
        #expect(store.older == .loading)
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.messages.count == 50)
        gate.open()
        try await waitUntil { store.messages.count == 100 }
        #expect(backend.historyCount == asked + 1)
    }

    @Test func aReadAheadThatFailsIsReadAgainWhenThePageIsWanted() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        backend.failNextHistory = 1
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.older == .idle)
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(backend.historyCount == asked + 2)
    }

    @Test func aChangeAboveTheWindowReadsThePageAheadAgain() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        try await Task.sleep(for: .milliseconds(50))
        // An edit to a message of the page that is held: the held copy is as it was before.
        let change = edited(backend, seq: 320, text: "edited above the window")
        backend.setHistoryMessage(change)
        store.apply(.message(change, eventSeq: 1))
        #expect(store.messages.count == 50)
        store.loadOlder()
        try await waitUntil { store.messages.count == 100 }
        #expect(store.message(id: "m320")?.text == "edited above the window")
        #expect(backend.historyCount == asked + 2)
    }

    @Test func aPageReadAheadForAnotherWindowIsNotLanded() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        try await Task.sleep(for: .milliseconds(50))
        // The window's top moves (two pages land), then comes back to a shorter window.
        for expected in [100, 150] {
            store.loadOlder()
            try await waitUntil { store.messages.count == expected }
        }
        #expect(store.trimOlder(keepingNewest: 80))
        #expect(store.messages.compactMap(\.seq) == Array(321...400))
        store.loadOlder()
        try await waitUntil { store.messages.count == 130 }
        #expect(store.messages.compactMap(\.seq) == Array(271...400))
    }

    @Test func aStoppedStoreLandsNoPageReadAhead() async throws {
        let (store, backend) = try await store(synced: false)
        let asked = backend.historyCount
        let gate = PreparationGate()
        backend.nextHistoryGate = gate
        store.prefetchOlder()
        try await waitUntil { backend.historyCount == asked + 1 }
        store.stop()
        gate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.messages.count == 50)
    }
}
