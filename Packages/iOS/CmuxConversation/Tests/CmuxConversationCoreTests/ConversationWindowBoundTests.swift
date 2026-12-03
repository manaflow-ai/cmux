import Foundation
import Testing
@testable import CmuxConversationCore

/// MEM-CAP for the Chief transcript: a reader who scrolls far up bounds the window from below
/// (`trimNewer`), so the messages held stay within a cap wherever the reader is, as PagedList's
/// `.window(N)` does. The newest messages wait in the device's history and come back as the
/// reader scrolls down (`loadNewer`) or asks for them (`showNewest`).
@MainActor
@Suite(.serialized) struct ConversationWindowBoundTests {
    private struct Unsettled: Error {}

    /// `waitUntil` that throws on timeout, so the paging loops below end in a failure, not a hang.
    private func settle(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now <= deadline else {
                Issue.record("condition not met before timeout")
                throw Unsettled()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "window-\(UUID().uuidString)")
    }

    /// A connected store over `total` messages, the device's history on, with `pages` loaded.
    private func loadedStore(total: Int, pageSize: Int = 30, pages: Int) async throws
        -> (ScriptedBackend, ConversationStore, ConversationTranscriptCache) {
        let cache = ConversationTranscriptCache(directory: directory(), writeDelay: .milliseconds(1))
        cache.activate(account: "user_a")
        let backend = ScriptedBackend(total: total)
        let store = ConversationStore(backend: backend, pageSize: pageSize)
        store.useTranscriptCache(cache, key: "k")
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await settle { store.hasLoadedNewest }
        for page in 1..<pages {
            store.loadOlder()
            try await settle { store.messages.count == pageSize * (page + 1) }
        }
        return (backend, store, cache)
    }

    private func readNewerToTheEnd(_ store: ConversationStore) async throws {
        while store.isDetached {
            let count = store.messages.count
            store.loadNewer()
            try await settle { store.messages.count > count || !store.isDetached }
        }
    }

    @Test func trimNewerKeepsTheReaderAndReadsTheRestBackFromTheDevice() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.messages.compactMap(\.seq) == Array(161...400))
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        #expect(store.isDetached)
        #expect(store.messages.compactMap(\.seq) == Array(161...230))
        #expect(changes.first == .reset)
        let asked = backend.historyCount
        try await readNewerToTheEnd(store)
        #expect(store.messages.compactMap(\.seq) == Array(161...400))
        // The device gave them back: no server read.
        #expect(backend.historyCount == asked)
    }

    @Test func arrivalsBelowADetachedWindowWaitOnTheDeviceAndCount() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        store.apply(.readState(ConversationReadState(lastReadSeq: 400, unreadCount: 0, headSeq: 400)))
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        for seq in 401...405 {
            store.apply(.message(backend.makeMessage(seq: seq, sender: "lc"), eventSeq: seq))
        }
        // Not in the window, counted for the newest-rows pill and as unread.
        #expect(store.messages.last?.seq == 230)
        #expect(store.newestArrivals == 5)
        #expect(store.unreadCount == 5)
        // An edit of a message below the window goes to the device too.
        var edited = backend.makeMessage(seq: 300, sender: "lc")
        edited.text = "edited below the window"
        store.apply(.message(edited, eventSeq: 406))
        #expect(store.message(id: "m300") == nil)
        try await readNewerToTheEnd(store)
        #expect(store.messages.compactMap(\.seq) == Array(161...405))
        #expect(store.message(id: "m300")?.text == "edited below the window")
        #expect(store.newestArrivals == 0)
    }

    @Test func viewingReadsArrivalsBelowTheWindow() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        store.apply(.readState(ConversationReadState(lastReadSeq: 400, unreadCount: 0, headSeq: 400)))
        store.setViewing(true)
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        store.apply(.message(backend.makeMessage(seq: 401, sender: "lc"), eventSeq: 1))
        #expect(store.lastReadSeq == 401)
        #expect(store.unreadCount == 0)
        #expect(store.newestArrivals == 1)
    }

    @Test func showNewestBringsTheNewestBackAtOnce() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        for seq in 401...403 {
            store.apply(.message(backend.makeMessage(seq: seq, sender: "lc"), eventSeq: seq))
        }
        var changes: [ConversationStoreChange] = []
        store.onChange = { changes.append($0) }
        store.showNewest()
        #expect(!store.isDetached)
        #expect(store.messages.last?.seq == 403)
        #expect(store.messages.count <= ConversationTranscriptCache.limit)
        #expect(store.messages.compactMap(\.seq) == Array((403 - store.messages.count + 1)...403))
        #expect(changes.contains(.reset))
        // Older history pages back in above the newest.
        let count = store.messages.count
        store.loadOlder()
        try await settle { store.messages.count > count }
    }

    @Test func aSendWhileDetachedGoesUnderTheNewest() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        store.send(text: "hello")
        #expect(!store.isDetached)
        #expect(store.messages.last?.text == "hello")
        #expect(store.messages.dropLast().last?.seq == 400)
    }

    @Test func theTypingIndicatorWaitsWithTheNewest() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        store.apply(.typing(participantID: "lc", isTyping: true))
        #expect(store.transcriptTypingParticipantIDs == ["lc"])
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        #expect(store.transcriptTypingParticipantIDs.isEmpty)
        store.showNewest()
        #expect(store.transcriptTypingParticipantIDs == ["lc"])
    }

    @Test func aLaggedReconnectWhileDetachedReadsTheServerOnReturn() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        let asked = backend.historyCount
        // Messages the dropped session never delivered.
        backend.total = 410
        store.apply(.connected(info: backend.info, meID: "me", lagged: true))
        #expect(backend.historyCount == asked)
        #expect(store.isDetached)
        store.showNewest()
        try await settle { store.messages.last?.seq == 410 }
        #expect(backend.historyCount > asked)
    }

    @Test func trimNewerNeedsTheDeviceHistoryAndNoSendInFlight() async throws {
        let backend = ScriptedBackend(total: 400)
        let plain = ConversationStore(backend: backend, pageSize: 30)
        plain.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await settle { plain.hasLoadedNewest }
        #expect(!plain.trimNewer(below: "m380", keepingBelow: 5))

        let (sending, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        sending.holdSend = true
        store.send(text: "in flight")
        #expect(!store.trimNewer(below: "m200", keepingBelow: 30))
        sending.releaseSend()
    }

    @Test func trimNewerKeepsRowsTheInterfaceHoldsOpen() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30, preserving: ["s:m260"]))
        #expect(store.messages.last?.seq == 260)
    }

    /// A gap in the device's rows below the window (a write that never landed) is never skipped:
    /// the rows past it stay out and the server fills from the newest down to the window.
    @Test func aGapInTheDeviceHistoryIsFilledFromTheServer() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        cache.flush()
        _ = try await cache.run(cache.scope) { db in try db.write("k", messages: [], deleting: ["m300"]) }
        try await readNewerToTheEnd(store)
        try await settle { store.message(id: "m300") != nil && store.messages.last?.seq == 400 }
        let seqs = store.messages.compactMap(\.seq)
        #expect(seqs == Array(seqs.first!...400))
    }

    /// The device can't give the rows back (an account switch while detached): the server does.
    @Test func aFailedDeviceReadFallsBackToTheServer() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        cache.activate(account: "user_b")
        store.loadNewer()
        try await settle { !store.isDetached && store.messages.last?.seq == 400 }
        let seqs = store.messages.compactMap(\.seq)
        #expect(seqs == Array(seqs.first!...400))
    }

    /// A long stream into a detached window keeps a bounded record and the exact unread count.
    @Test func aLongStreamWhileDetachedStaysBounded() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        store.apply(.readState(ConversationReadState(lastReadSeq: 400, unreadCount: 0, headSeq: 400)))
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        let count = ConversationStore.detachedIncomingLimit + 500
        for seq in 401...(400 + count) {
            store.apply(.message(backend.makeMessage(seq: seq, sender: "lc"), eventSeq: seq))
        }
        #expect(store.unreadCount == count)
        #expect(store.newestArrivals == count)
        // Another device read part of the stream, past the folded ones: still exact.
        store.apply(.readState(ConversationReadState(lastReadSeq: 400 + count - 10, unreadCount: 10, headSeq: 400 + count)))
        #expect(store.unreadCount == 10)
    }

    /// An edit made to a row the detached window shares with the device's snapshot of the newest
    /// is what the newest shows when the reader jumps back (never the old text).
    @Test func anEditInsideADetachedWindowSurvivesShowNewest() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        var edited = backend.makeMessage(seq: 210, sender: "lc")
        edited.text = "edited inside the window"
        store.apply(.message(edited, eventSeq: 401))
        #expect(store.message(id: "m210")?.text == "edited inside the window")
        // The same turn as the edit: no save has run yet.
        store.showNewest()
        #expect(!store.isDetached)
        #expect(store.message(id: "m210")?.text == "edited inside the window")
    }

    /// A message deleted for me never comes back through a live change that lands below a
    /// detached window: not in the window, not in the snapshot of the newest, not on the device.
    @Test func aDeletedMessageStaysOffTheDeviceWhileDetached() async throws {
        let (backend, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        let rowID = try #require(store.message(id: "m300")?.rowID)
        store.deleteLocally(rowIDs: [rowID])
        store.saveTranscript()
        cache.flush()
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        var edited = backend.makeMessage(seq: 300, sender: "lc")
        edited.text = "edited after delete"
        store.apply(.message(edited, eventSeq: 401))
        cache.flush()
        // Neither the snapshot of the newest (what a later open shows first) nor the device's rows.
        #expect(cache.cached("k")?.messages.contains { $0.id == "m300" } == false)
        let stored = await cache.newer("k", afterSeq: 299, limit: 1)
        #expect(stored?.messages.first?.id != "m300")
        try await readNewerToTheEnd(store)
        #expect(store.message(id: "m300") == nil)
    }

    /// A Send Later row cancelled elsewhere while the window is detached does not come back
    /// when the window holds the newest again.
    @Test func aCancelledSendLaterRowStaysGoneAfterAttach() async throws {
        let (_, store, cache) = try await loadedStore(total: 400, pages: 8)
        defer { cache.removeAll() }
        #expect(store.trimNewer(below: "m200", keepingBelow: 30))
        let scheduled = ConversationMessage(id: "sched-x", seq: nil, clientMessageID: "x", senderID: "me", sentAt: Date(),
                                            text: "later", delivery: .sent, scheduledAt: Date().addingTimeInterval(600))
        store.apply(.message(scheduled, eventSeq: 401))
        store.apply(.scheduledRemoved(id: "sched-x", clientMessageID: "x", eventSeq: 402))
        store.showNewest()
        #expect(!store.isDetached)
        #expect(store.message(id: "sched-x") == nil)
    }

    /// MEM-CAP: 10,000 messages, read from the newest to the first and back down. The window
    /// never holds more than the cap, as the transcript bounds it (the reader keeps the window
    /// within `windowTrimThreshold` plus a page), and every message is read once each way.
    @Test func tenThousandMessagesStayWithinTheCapBothWays() async throws {
        let total = 10_000
        let pageSize = 50
        let cap = ConversationStore.windowTrimThreshold + pageSize
        let (_, store, cache) = try await loadedStore(total: total, pageSize: pageSize, pages: 1)
        defer { cache.removeAll() }
        var most = store.messages.count
        // Up: the reader sits a screen below the top of the window.
        while store.older != .exhausted {
            let oldest = store.messages.first?.seq
            store.loadOlder()
            try await settle { store.messages.first?.seq != oldest || store.older == .exhausted }
            most = max(most, store.messages.count)
            if store.messages.count > ConversationStore.windowTrimThreshold {
                let reader = store.messages[min(20, store.messages.count - 1)].id
                #expect(store.trimNewer(below: reader))
            }
        }
        #expect(store.messages.first?.seq == 1)
        #expect(store.isDetached)
        // Down: the reader sits a screen above the bottom of the window.
        while store.isDetached {
            let count = store.messages.count, newest = store.messages.last?.seq
            store.loadNewer()
            try await settle { store.messages.last?.seq != newest || !store.isDetached || store.messages.count < count }
            most = max(most, store.messages.count)
            if store.messages.count > ConversationStore.windowTrimThreshold {
                #expect(store.trimOlder(keepingNewest: ConversationStore.windowKeepCount))
            }
        }
        #expect(most <= cap)
        #expect(store.messages.last?.seq == total)
        let seqs = store.messages.compactMap(\.seq)
        #expect(seqs == Array((total - seqs.count + 1)...total))
    }
}
