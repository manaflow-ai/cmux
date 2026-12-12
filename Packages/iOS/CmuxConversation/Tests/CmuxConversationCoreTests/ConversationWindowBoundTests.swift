import Foundation
import Testing
@testable import CmuxConversationCore

/// The window is bounded on both sides. Before, it always held the newest message and only
/// grew upward, trimmed only for a reader resting at the bottom: a reader who went up through a
/// long conversation held every message they passed (measured: 10,050 messages in memory after
/// 200 pages). Now the side far from the reader leaves memory, the newest side is read back
/// from the device's history as they come down, and what arrives meanwhile is kept aside.
@MainActor
@Suite(.serialized) struct ConversationWindowBoundTests {
    static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "window-\(UUID().uuidString)")
    }

    /// A store on `total` messages with the newest `loaded` of them in its window.
    private func store(total: Int, loaded: Int, pageSize: Int = 50, cache: ConversationTranscriptCache? = nil,
                       clientID: String = "client-1") async throws -> (ConversationStore, ScriptedBackend) {
        let backend = ScriptedBackend(total: total)
        let store = ConversationStore(backend: backend, pageSize: pageSize, makeClientMessageID: { clientID })
        if let cache { store.useTranscriptCache(cache, key: "k") }
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }
        while store.messages.count < loaded {
            let before = store.messages.count
            store.loadOlder()
            try await waitUntil { store.messages.count > before }
        }
        return (store, backend)
    }

    private func expectIndexed(_ store: ConversationStore) {
        for (index, message) in store.messages.enumerated() {
            #expect(store.messageIndex(id: message.id) == index)
        }
    }

    @Test func aReaderFarUpLetsTheNewestSideGo() async throws {
        let (store, _) = try await store(total: 400, loaded: 300)
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        #expect(store.isAtNewest)
        #expect(store.trimNewer(keepingOldest: 100))
        #expect(store.messages.compactMap(\.seq) == Array(101...200))
        #expect(!store.isAtNewest)
        // The newest messages stay at hand for the list preview, alerts and the jump back.
        #expect(store.newestLoaded.compactMap(\.seq) == Array(301...400))
        #expect(changes.first == .reset)
        expectIndexed(store)
        // The older pager still works above a window that is away from the newest messages.
        store.loadOlder()
        try await waitUntil { store.messages.count == 150 }
        #expect(store.messages.compactMap(\.seq) == Array(51...200))
        expectIndexed(store)
    }

    @Test func newerPagesComeBackFromTheDeviceHistory() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(total: 400, loaded: 300, cache: cache)
        #expect(store.trimNewer(keepingOldest: 100))
        let asked = backend.historyCount
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }

        store.loadNewer()
        #expect(store.isLoadingNewer)
        try await waitUntil { store.messages.count == 150 }
        #expect(store.messages.compactMap(\.seq) == Array(101...250))
        #expect(!store.isAtNewest)
        #expect(changes.contains(.appended))
        expectIndexed(store)

        // The page that reaches the newest messages kept aside (251...300, then 301...400)
        // joins them: the window holds the newest message again, each message once.
        store.loadNewer()
        try await waitUntil { store.isAtNewest }
        #expect(store.messages.compactMap(\.seq) == Array(101...400))
        #expect(store.newestLoaded.count == store.messages.count)
        expectIndexed(store)
        // Every page came from the device: the server was not asked.
        #expect(backend.historyCount == asked)
    }

    @Test func withoutDeviceHistoryNewerPagesComeFromTheServer() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        let asked = backend.historyCount
        store.loadNewer()
        try await waitUntil { store.messages.count == 150 }
        #expect(store.messages.compactMap(\.seq) == Array(101...250))
        #expect(backend.historyCount == asked + 1)
        store.loadNewer()
        try await waitUntil { store.isAtNewest }
        #expect(store.messages.compactMap(\.seq) == Array(101...400))
        expectIndexed(store)
    }

    /// A stretch of numbers the server no longer holds, longer than a page, lies below the
    /// window: the page above it continues the window. An empty page there does not mean the
    /// newest messages are next (joining them would skip what lies between).
    @Test func aStretchWithNoMessagesBelowTheWindowIsPassedOver() async throws {
        let (store, backend) = try await store(total: 600, loaded: 500)
        #expect(store.trimNewer(keepingOldest: 100))
        #expect(store.messages.compactMap(\.seq) == Array(101...200))
        backend.missingSeqs = 201...330
        store.loadNewer()
        try await waitUntil { store.messages.count > 100 }
        #expect(store.messages.compactMap(\.seq) == Array(101...200) + Array(331...350))
        #expect(!store.isAtNewest)
        while !store.isAtNewest {
            let before = store.messages.count
            store.loadNewer()
            try await waitUntil { store.messages.count > before || store.isAtNewest }
        }
        #expect(store.messages.compactMap(\.seq) == Array(101...200) + Array(331...600))
        expectIndexed(store)
    }

    @Test func whatArrivesBelowTheWindowIsKeptAsideAndTheTranscriptDoesNotChange() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        store.apply(.message(backend.makeMessage(seq: 401, sender: "lc"), eventSeq: 1))
        backend.total = 401
        // No row changed for the reader up in history.
        #expect(store.messages.compactMap(\.seq) == Array(101...200))
        #expect(!changes.contains { if case .live = $0 { return true } else { return false } })
        #expect(!changes.contains(.reset))
        #expect(store.newestLoaded.last?.seq == 401)
        // An edit of a message kept aside applies there.
        var edited = backend.makeMessage(seq: 399, sender: "lc")
        edited.text = "edited"
        store.apply(.message(edited, eventSeq: 2))
        #expect(store.newestLoaded.first { $0.seq == 399 }?.text == "edited")

        // Coming back down, the window ends on it, once.
        while !store.isAtNewest {
            let before = store.messages.count
            store.loadNewer()
            try await waitUntil { store.messages.count > before || store.isAtNewest }
        }
        #expect(store.messages.compactMap(\.seq) == Array(101...401))
        #expect(store.message(id: "m399")?.text == "edited")
        expectIndexed(store)
    }

    @Test func anEditBetweenTheWindowAndTheNewestReachesTheDeviceCopy() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let (store, backend) = try await store(total: 400, loaded: 300, cache: cache)
        #expect(store.trimNewer(keepingOldest: 100))
        // m250 is in neither the window (101...200) nor the newest kept aside (301...400).
        var edited = backend.makeMessage(seq: 250, sender: "lc")
        edited.text = "edited while away"
        store.apply(.message(edited, eventSeq: 1))
        #expect(store.message(id: "m250") == nil)
        store.loadNewer()
        try await waitUntil { store.messages.count == 150 }
        #expect(store.message(id: "m250")?.text == "edited while away")
    }

    @Test func theJumpBackShowsTheNewestAtOnce() async throws {
        let (store, _) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        #expect(store.showNewest())
        #expect(store.isAtNewest)
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        #expect(changes.first == .reset)
        expectIndexed(store)
        #expect(!store.showNewest())
        // The rows above reload as pages.
        store.loadOlder()
        try await waitUntil { store.messages.count == 150 }
        #expect(store.messages.compactMap(\.seq) == Array(251...400))
    }

    @Test func aSendFromFarUpLandsUnderTheNewestMessage() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        backend.holdSend = true
        let rowID = try #require(store.send(text: "from far up"))
        #expect(store.isAtNewest)
        #expect(store.messages.last?.rowID == rowID)
        #expect(store.messages.dropLast().last?.seq == 400)
        backend.releaseSend()
    }

    /// The return to the newest messages replaces the window: a reply sent from far up in
    /// history lost its quote, because the message it answers was no longer loaded.
    @Test func aReplySentFromFarUpKeepsItsQuote() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        backend.holdSend = true
        _ = try #require(store.send(text: "about that one", replyToID: "m150"))
        #expect(store.isAtNewest)
        #expect(store.message(id: "m150") == nil)
        #expect(store.quoted(id: "m150")?.seq == 150)
        // The next return keeps only what its own rows quote.
        #expect(store.quoted(id: "m151") == nil)
        backend.releaseSend()
    }

    /// A Send Later row made in a window far up in history sat at that window's end. Sent, it
    /// became the newest message there, the pager took it for the window's newest, and the
    /// messages between could no longer be reached.
    @Test func aSendLaterRowFromFarUpSitsUnderTheNewestMessage() async throws {
        let (store, _) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        let rowID = try #require(store.scheduleSend(text: "later", at: Date().addingTimeInterval(3600)))
        #expect(store.isAtNewest)
        #expect(store.messages.last?.rowID == rowID)
        #expect(store.messages.dropLast().last?.seq == 400)
        // And the row stays through another return to the newest messages.
        #expect(!store.showNewest())
        #expect(store.messages.last?.rowID == rowID)
    }

    /// A tapback's answer came back after a send had replaced the window: the old message was
    /// appended under the newest one, then sorted to the top as the window's oldest, and the
    /// pages between it and the window were skipped.
    @Test func anAnswerForAMessageTheWindowLeftAddsNoRow() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        #expect(store.trimNewer(keepingOldest: 100))
        let gate = PreparationGate()
        backend.reactionAnswerGate = gate
        store.react(messageID: "m150", reaction: .heart)
        #expect(store.showNewest())
        gate.open()
        try await waitUntil { backend.reactionsAnswered == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(store.message(id: "m150") == nil)
        #expect(store.messages.compactMap(\.seq) == Array(301...400))
        expectIndexed(store)
        // A message the window still holds takes its answer as before.
        store.react(messageID: "m350", reaction: .thumbsup)
        try await waitUntil { backend.reactionsAnswered == 2 }
        try await waitUntil { store.message(id: "m350")?.reactions.first?.reaction == .thumbsup }
        #expect(store.messages.count == 100)
    }

    /// The catch-up arrow points up, at a first unread message above the reader. With the
    /// window far up in history the unread messages are below it: the arrow showed, and a tap
    /// on it did nothing.
    @Test func unreadMessagesBelowTheWindowAreNotAboveTheReader() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        store.apply(.readState(ConversationReadState(lastReadSeq: 400, unreadCount: 0, headSeq: 400)))
        store.setViewing(true)
        #expect(store.trimNewer(keepingOldest: 100))
        #expect(!store.catchUpIsBelowWindow)
        store.setViewing(false)
        store.apply(.message(backend.makeMessage(seq: 401, sender: "lc"), eventSeq: 1))
        store.setViewing(true)
        #expect(store.catchUpMarker != nil)
        #expect(store.catchUpTarget == nil)
        #expect(store.catchUpIsBelowWindow)
        // Back at the newest messages the first unread one is in the window.
        #expect(store.showNewest())
        #expect(!store.catchUpIsBelowWindow)
    }

    @Test func aRowThatExistsOnlyHereKeepsTheNewestSide() async throws {
        let (store, backend) = try await store(total: 400, loaded: 300)
        backend.failNextSend = true
        _ = try #require(store.send(text: "not delivered"))
        try await waitUntil { store.messages.last?.delivery?.isFailed == true }
        // The failed send's text exists only in the window: nothing is dropped.
        #expect(!store.trimNewer(keepingOldest: 100))
        #expect(store.isAtNewest)
        #expect(store.messages.count == 301)
    }

    @Test func theSideFarFromTheReaderGoes() async throws {
        let threshold = ConversationStore.windowTrimThreshold, keep = ConversationStore.windowKeepCount
        // A reader near the top of a window over the threshold: the newest side goes.
        let (upper, _) = try await store(total: 3000, loaded: threshold + 100, pageSize: 100)
        let oldest = try #require(upper.messages.first?.seq)
        #expect(upper.boundWindow(readerIndex: 20))
        #expect(upper.messages.count == keep)
        #expect(upper.messages.first?.seq == oldest)
        #expect(!upper.isAtNewest)
        // Under the threshold nothing is trimmed.
        #expect(!upper.boundWindow(readerIndex: 20))

        // A reader near the bottom: the oldest side goes, and the window keeps the newest message.
        let (lower, _) = try await store(total: 3000, loaded: threshold + 100, pageSize: 100)
        #expect(lower.boundWindow(readerIndex: threshold))
        #expect(lower.messages.count == keep)
        #expect(lower.messages.last?.seq == 3000)
        #expect(lower.isAtNewest)
    }

    @Test func aReaderGoingUpAndDownALongConversationStaysWithinTheBound() async throws {
        let cache = ConversationTranscriptCache(directory: Self.directory())
        defer { cache.removeAll() }
        let threshold = ConversationStore.windowTrimThreshold
        let (store, backend) = try await store(total: 6000, loaded: 100, pageSize: 100, cache: cache)
        var most = 0
        // Up 40 pages, bounding after each landing as the transcript does.
        for _ in 0..<40 {
            let before = store.messages.first?.seq
            store.loadOlder()
            try await waitUntil { store.messages.first?.seq != before }
            most = max(most, store.messages.count)
            store.boundWindow(readerIndex: 10)
        }
        #expect(most <= threshold + 100)
        #expect(!store.isAtNewest)
        #expect(store.messages.first?.seq == 1901)
        #if DEBUG
        // What the cache remembers of its writes follows the window, not the 4,100 messages read.
        #expect(cache.heldMessageCount <= threshold + 100 + ConversationStore.newestKeptCount * 2
            + ConversationTranscriptCache.writtenSlack + ConversationTranscriptCache.limit)
        #endif
        // And back down to the newest message, from the device's history.
        let asked = backend.historyCount
        while !store.isAtNewest {
            let before = store.messages.last?.seq
            store.loadNewer()
            try await waitUntil { store.messages.last?.seq != before || store.isAtNewest }
            most = max(most, store.messages.count)
            store.boundWindow(readerIndex: store.messages.count - 10)
        }
        // The page that reaches the newest messages brings the ones kept aside with it.
        #expect(most <= threshold + 100 + ConversationStore.newestKeptCount * 2)
        #expect(store.messages.last?.seq == 6000)
        #expect(backend.historyCount == asked)
        // No gap and no repeat in what the window holds.
        let seqs = store.messages.compactMap(\.seq)
        #expect(seqs == Array((seqs.first ?? 0)...6000))
        expectIndexed(store)
    }

    /// A save compares only the messages a change may have touched (the store's journal): an
    /// edit deep in the window still reaches the disk.
    @Test func anEditDeepInTheWindowIsSaved() async throws {
        let directory = Self.directory()
        let cache = ConversationTranscriptCache(directory: directory)
        let (store, backend) = try await store(total: 100, loaded: 100, cache: cache)
        try await waitUntil { cache.cached("k")?.messages.last?.seq == 100 }
        var edited = backend.makeMessage(seq: 40, sender: "lc")
        edited.text = "edited deep in the window"
        store.apply(.message(edited, eventSeq: 1))
        store.saveTranscript()
        cache.flush()
        let relaunched = ConversationTranscriptCache(directory: directory)
        defer { relaunched.removeAll() }
        let page = await relaunched.older("k", beforeSeq: 41, limit: 1)
        #expect(page?.messages.first?.text == "edited deep in the window")
    }

    /// A window can pass twice what a trim keeps (a trim is refused while a Send Later row or
    /// an unsent send sits at the bottom, or a reply bar is open). The half the reader is not
    /// in was then cut to `windowKeepCount` messages, and a reader between the two had the
    /// rows on screen dropped under them.
    @Test(arguments: [1100, 1400])
    func aTrimOfAWindowGrownLargeKeepsTheReadersOwnRows(reader: Int) async throws {
        let (store, _) = try await store(total: 2700, loaded: 2600, pageSize: 200)
        #expect(store.messages.count == 2600)
        let reading = store.messages[reader].id
        #expect(store.boundWindow(readerIndex: reader))
        let index = try #require(store.messageIndex(id: reading))
        // With `windowReaderMargin` messages beyond the reader on the side that went.
        #expect(index >= ConversationStore.windowReaderMargin)
        #expect(store.messages.count - index > ConversationStore.windowReaderMargin)
        #expect(store.messages.count < 2600)
        expectIndexed(store)
    }

    /// At the usual size (just past the threshold) the trim keeps what it kept before.
    @Test func aTrimJustPastTheThresholdKeepsTheUsualCount() async throws {
        let (store, _) = try await store(total: 1700, loaded: 1600, pageSize: 200)
        #expect(store.boundWindow(readerIndex: 100))
        #expect(store.messages.count == ConversationStore.windowKeepCount)
        #expect(!store.isAtNewest)
        let (resting, _) = try await self.store(total: 1700, loaded: 1600, pageSize: 200)
        #expect(resting.boundWindow(readerIndex: 1500))
        #expect(resting.messages.count == ConversationStore.windowKeepCount)
        #expect(resting.isAtNewest)
    }
}

/// The device's history reads a page in either direction.
@Suite struct ConversationHistoryNewerTests {
    @Test func theNewerPageContinuesTheWindowInsideTheSyncedRange() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "newer-\(UUID().uuidString)")
        let cache = ConversationTranscriptCache(directory: directory)
        let messages = (1...40).map { ConversationMessage(id: "m\($0)", seq: $0, clientMessageID: nil, senderID: "lc",
                                                          sentAt: Date(timeIntervalSince1970: Double($0)), text: "m\($0)") }
        await MainActor.run { cache.save("k", info: nil, meID: "me", messages: messages) }
        // The write that waits is part of the answer: no flush between the save and the read.
        let page = await cache.newer("k", afterSeq: 10, limit: 5)
        #expect(page?.compactMap(\.seq) == [11, 12, 13, 14, 15])
        #expect(await cache.newer("k", afterSeq: 38, limit: 5)?.compactMap(\.seq) == [39, 40])
        // Past what the device holds: nothing (the store asks the server).
        #expect(await cache.newer("k", afterSeq: 40, limit: 5)?.isEmpty == true)
        #expect(await cache.newer("k", afterSeq: 90, limit: 5)?.isEmpty == true)
        #expect(await cache.newer("other", afterSeq: 1, limit: 5)?.isEmpty == true)
        await MainActor.run { cache.removeAll() }
    }

    /// The store saves the whole window before it lets the newest side go, and again a moment
    /// later as the reader pages on: both saves wait for one write. The stretch between the
    /// window and the newest messages was in the first, so the device holds it without a gap.
    /// Before, only the last save's stretches counted, the stored range stayed at the newest
    /// messages, and every page on the way back down was read from the server.
    @Test func aWindowThatMovedOnBeforeTheWriteStillCounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "newer-\(UUID().uuidString)")
        let cache = ConversationTranscriptCache(directory: directory)
        func messages(_ range: ClosedRange<Int>) -> [ConversationMessage] {
            range.map { ConversationMessage(id: "m\($0)", seq: $0, clientMessageID: nil, senderID: "lc",
                                            sentAt: Date(timeIntervalSince1970: Double($0)), text: "m\($0)") }
        }
        await MainActor.run {
            cache.save("k", info: nil, meID: "me", messages: messages(101...400))
            // The newest side left memory and an older page landed, before any write.
            cache.save("k", info: nil, meID: "me", messages: messages(51...200), newest: messages(301...400))
        }
        #expect(await cache.newer("k", afterSeq: 200, limit: 50)?.compactMap(\.seq) == Array(201...250))
        #expect(await cache.syncedRange("k")?.oldestSeq == 51)
        #expect(await cache.syncedRange("k")?.newestSeq == 400)
        await MainActor.run { cache.removeAll() }
    }

    /// A save compares the messages between the front and the end its caller knows unchanged
    /// (the store's journal: a page that landed above a long window is the only part that
    /// changed), and writes what differs there.
    @Test func aSaveComparesOnlyWhatLiesBetweenTheUnchangedFrontAndEnd() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "newer-\(UUID().uuidString)")
        let cache = ConversationTranscriptCache(directory: directory)
        func messages(_ range: ClosedRange<Int>, text: String = "m") -> [ConversationMessage] {
            range.map { ConversationMessage(id: "m\($0)", seq: $0, clientMessageID: nil, senderID: "lc",
                                            sentAt: Date(timeIntervalSince1970: Double($0)), text: "\(text)\($0)") }
        }
        await MainActor.run {
            cache.save("k", info: nil, meID: "me", messages: messages(51...100))
            // A page landed above: 50 new messages, and the 50 under them as they were.
            cache.save("k", info: nil, meID: "me", messages: messages(1...50) + messages(51...100), unchangedSuffix: 50)
        }
        cache.flush()
        #expect(await cache.storedCount("k") == 100)
        #expect(await cache.syncedRange("k")?.oldestSeq == 1)
        await MainActor.run {
            // Only the stretch in between is looked at: m20 there is written, m5 (front) and
            // m90 (end) are taken on the caller's word.
            cache.save("k", info: nil, meID: "me", messages: messages(1...100, text: "edited"), unchangedPrefix: 10, unchangedSuffix: 50)
        }
        cache.flush()
        let relaunched = ConversationTranscriptCache(directory: directory)
        #expect(await relaunched.older("k", beforeSeq: 21, limit: 1)?.messages.first?.text == "edited20")
        #expect(await relaunched.older("k", beforeSeq: 6, limit: 1)?.messages.first?.text == "m5")
        #expect(await relaunched.older("k", beforeSeq: 91, limit: 1)?.messages.first?.text == "m90")
        // What the cache remembers of its writes is still every message of the window.
        #expect(await MainActor.run { cache.heldMessageCount } == 200)
        await MainActor.run { cache.removeAll() }
    }

    @Test func stretchesThatTouchBecomeOne() {
        #expect(ConversationTranscriptCache.joined([301...400, 51...200, 101...300]) == [51...400])
        #expect(ConversationTranscriptCache.joined([301...400, 51...200]) == [51...200, 301...400])
        #expect(ConversationTranscriptCache.joined([201...300, 51...200]) == [51...300])
        #expect(ConversationTranscriptCache.joined([]).isEmpty)
    }
}
