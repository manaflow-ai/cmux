import CmuxConversationCore
import CmuxMobileTransport
import CryptoKit
import Foundation
import Observation
import Testing
@testable import CmuxMobileChief

/// A page of older messages that lands from this phone's history is read again from the Mac, a
/// round trip later (`ConversationStore.refreshOlder`). Aziz, 2026-12-14, on his iPhone: "In this
/// video I Still experience hitches": while he flung into older messages of his own Chief for the
/// first time, the display held 50 to 67 ms about every 0.3 s. These run that path with the Mac's
/// real wire decoding (`ChiefDaemonBackend` over a link) on messages shaped like his: reports
/// with bold, lists, links, code and tables, photos, videos with posters, reply quotes,
/// tapbacks, edits, link previews, questions and his own with their delivery state.
@Suite(.serialized) @MainActor struct ChiefDevicePageRefreshTests {
    // MARK: A working conversation, as the owner holds it

    static let sentences = [
        "The build for feat-cmux-next finished and every check passed.",
        "Two agents touched the same file, so I asked the second one to rebase on the first.",
        "It took 41 minutes, most of it waiting for a build slot.",
        "The terminal reattached in one round trip and the scrollback came back whole.",
        "I could not reach your Mac for a minute; the messages you sent meanwhile were delivered when it came back.",
    ]

    static func paragraph(_ seq: Int, _ count: Int) -> String {
        (0..<count).map { sentences[(seq + $0) % sentences.count] }.joined(separator: " ")
    }

    static func report(_ seq: Int, table: Bool) -> String {
        var parts = ["**Update \(seq).** " + paragraph(seq, 5)]
        parts.append((0..<5).map { "- **Step \($0 + 1):** \(paragraph(seq + $0, 2))" }.joined(separator: "\n"))
        parts.append("It is at [cmux#\(40_000 + seq)](https://github.com/manaflow-ai/cmux/pull/\(40_000 + seq)), and `cargo test -p cmux-tui keeps_order` passes.")
        if table { parts.append("| Agent | State |\n| --- | --- |\n| Claude in cmux | opened a pull request |\n| The docs agent | is waiting on a permission |") }
        parts.append(paragraph(seq + 2, 4))
        return parts.joined(separator: "\n\n")
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// An attachment's bytes, different for each message.
    static func bytes(_ seq: Int, _ what: String) -> Data { tinyPNG + Data("\(what)-\(seq)".utf8) }

    /// When a message was sent: a minute apart, some with the microseconds a daemon writes.
    static func sent(_ seq: Int) -> String {
        let time = String(format: "2026-10-%02dT%02d:%02d:07", 1 + (seq / 1440) % 28, (seq / 60) % 24, seq % 60)
        return time + (seq % 3 == 0 ? ".123456Z" : seq % 3 == 1 ? ".123Z" : "Z")
    }

    struct Seeded {
        /// The bytes the owner holds, by the key the phone keeps them under (a photo's hash, a
        /// video poster's hash).
        var bytes: [String: Data] = [:]
        /// How many attachments (photos and video posters) the messages of each seq carry.
        var attachments: [Int: Int] = [:]
    }

    /// `count` messages, ten shapes in turn (the seq is the message's place, from 1).
    @discardableResult
    static func seed(_ daemon: FakeDaemon, count: Int) -> Seeded {
        var seeded = Seeded()
        for seq in 1...count {
            var fields: [String: Any] = ["created_at": sent(seq)]
            switch seq % 10 {
            case 0:
                daemon.seed(parts: [["type": "text", "text": report(seq, table: false)]], fields: fields)
            case 1:
                daemon.seed(author: "user_local", parts: [["type": "text", "text": "what's the status?"]], fields: fields)
            case 2:
                daemon.seed(parts: [["type": "text", "text": report(seq, table: true)]], fields: fields)
            case 3:
                let photo = bytes(seq, "photo"), hash = sha256(photo)
                daemon.hold(photo, hash: hash)
                seeded.bytes[hash] = photo
                seeded.attachments[seq] = 1
                daemon.seed(parts: [["type": "text", "text": "Here is the chart."],
                                    ["type": "attachment", "hash": hash, "name": "chart.png", "mime_type": "image/png",
                                     "byte_count": photo.count, "width": 1200, "height": 900]], fields: fields)
            case 4:
                fields["reply_to"] = ["message_id": "msg_\(seq - 2)"]
                daemon.seed(author: "user_local", parts: [["type": "text", "text": paragraph(seq, 3)]], fields: fields)
            case 5:
                fields["edited_at"] = "2026-10-29T10:00:00.654321Z"
                fields["reactions"] = [["author": "user_local", "part_index": 0, "kind": ["tapback": "like"], "at": "2026-10-29T10:00:01.000Z"]]
                daemon.seed(parts: [["type": "text", "text": report(seq, table: false)]], fields: fields)
            case 6:
                let video = bytes(seq, "video"), poster = bytes(seq, "poster"), hash = sha256(video), posterHash = sha256(poster)
                daemon.hold(video, hash: hash, poster: poster)
                seeded.bytes[posterHash] = poster
                seeded.attachments[seq] = 1
                daemon.seed(parts: [["type": "attachment", "hash": hash, "name": "recording.mp4", "mime_type": "video/mp4",
                                     "byte_count": video.count, "width": 1280, "height": 720, "duration_ms": 12_400,
                                     "poster": ["hash": posterHash, "mime_type": "image/jpeg", "byte_count": poster.count]]], fields: fields)
            case 7:
                daemon.seed(parts: [["type": "text", "text": "The write-up: "],
                                    ["type": "link_preview", "url": "https://github.com/manaflow-ai/cmux/pull/\(40_000 + seq)"]], fields: fields)
            case 8:
                fields["reactions"] = [["author": "agent_mux", "part_index": 0, "kind": ["tapback": "love"], "at": "2026-10-29T10:00:02.000Z"]]
                daemon.seed(author: "user_local", parts: [["type": "text", "text": "ship it"]], fields: fields)
            default:
                var parts: [[String: Any]] = [["type": "text", "text": paragraph(seq, 2)],
                                              ["type": "work", "session": "s\(seq)", "status": "done", "preview": "swift test"]]
                if seq % 50 == 9 {
                    parts.append(["type": "question", "harness": "chief", "session": "chief",
                                  "items": [["id": "allow", "prompt": "Allow cargo test?", "multi_select": false, "allows_other": false,
                                             "options": [["id": "allow", "label": "Allow"], ["id": "deny", "label": "Don't Allow"]]]],
                                  "state": ["kind": "pending"]])
                }
                daemon.seed(parts: parts, fields: fields)
            }
        }
        daemon.setRead(count)
        return seeded
    }

    // MARK: The phone

    /// One launch of the app on a phone that talks to `mac`: its session, the Mac's backend and
    /// the history sync, with the conversation open on its newest page and its whole history
    /// synced to the phone.
    struct Phone {
        var session: ChiefSession
        var backend: ChiefDaemonBackend
        var sync: ChiefHistorySync
        var key: String
        /// Store changes between the newest page and the end of the sync.
        var changesWhileSyncing: [String]
        var questionChangesWhileSyncing: Int
        var mainMsWhileSyncing: Double
        var syncedMessages: Int
    }

    @MainActor final class Counts {
        var changes: [String] = []
        var lives = 0
        var questions = 0
    }

    static func watchQuestions(_ session: ChiefSession, _ counts: Counts) {
        withObservationTracking { _ = session.questions } onChange: {
            Task { @MainActor in
                counts.questions += 1
                watchQuestions(session, counts)
            }
        }
    }

    static func open(_ mac: ScriptedChiefMac, transcripts: ConversationTranscriptCache, kept: ChiefAttachmentBytes,
                     counts: Counts) async throws -> Phone {
        let link = MockMacLink { _, request in mac.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        let scope = try #require(ChiefAttachmentBytes.scope(accountID: "acct_1", macID: "mac-studio"))
        let session = ChiefSession(backend: ChiefOfflineBackend(), transcripts: transcripts, keptBytes: kept)
        session.macID = "mac-studio"
        let sync = ChiefHistorySync()
        session.historySync = sync
        watchQuestions(session, counts)
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief", keptBytes: kept, keptScope: scope)
        session.use(backend)
        // The session makes a new store for each backend: watched before `use`, the store
        // watched was the one it replaced, and every count of changes read 0.
        _ = session.store.addObserver { change in
            counts.changes.append("\(change)".prefix(24).description)
            if case .live = change { counts.lives += 1 }
        }
        let key = try #require(session.chiefTarget)
        try await waitUntil("the newest page") { session.store.hasLoadedNewest }
        counts.changes = []
        counts.questions = 0
        let mainBefore = mainThreadMs()
        if !sync.isSyncing(key), sync.reports[key] == nil { session.syncHistory() }
        try await waitUntil("the history to be synced to the phone") { sync.reports[key] != nil }
        let mainMs = mainThreadMs() - mainBefore
        let stored = await transcripts.storedCount(key)
        return Phone(session: session, backend: backend, sync: sync, key: key, changesWhileSyncing: counts.changes,
                     questionChangesWhileSyncing: counts.questions, mainMsWhileSyncing: mainMs, syncedMessages: stored)
    }

    /// Nothing more is asked of the Mac and nothing more changes in the store.
    static func settle(_ mac: ScriptedChiefMac, _ counts: Counts) async throws {
        var last = (-1, -1), quiet = 0
        while quiet < 3 {
            try await Task.sleep(for: .milliseconds(60))
            let now = (mac.daemon.commands.count, counts.changes.count)
            quiet = now == last ? quiet + 1 : 0
            last = now
        }
    }

    /// A message without what the phone's history never stores (`ConversationHistoryDatabase.stored`).
    static func stored(_ message: ConversationMessage) -> ConversationMessage {
        var message = message
        for index in message.attachments.indices {
            message.attachments[index].localData = nil
            message.attachments[index].video?.poster = nil
        }
        return message
    }

    /// The fields in which two messages differ, by name with both values.
    static func differences(_ a: ConversationMessage, _ b: ConversationMessage) -> [String] {
        func fields(_ message: ConversationMessage) -> [String: NSObject] {
            let data = (try? JSONEncoder().encode(message)) ?? Data()
            return ((try? JSONSerialization.jsonObject(with: data)) as? [String: NSObject]) ?? [:]
        }
        let one = fields(a), other = fields(b)
        return Set(one.keys).union(other.keys).sorted().compactMap { key in
            one[key] == other[key] ? nil : "\(key): \(one[key]?.description.prefix(120) ?? "none") / \(other[key]?.description.prefix(120) ?? "none")"
        }
    }

    struct PageResult: Encodable {
        var oldest: Int
        var messages: Int
        var attachments: Int
        var liveChanges: Int
        var changedMessages: Int
        var differingFields: [String]
        /// The main thread's own running time from asking for the page until the Mac's copy settled.
        var mainThreadMs: Double
        var postersShown: Int
        var photosShown: Int
    }

    /// Reads up `pages` pages from the phone's history, waiting after each for the Mac's copy of
    /// it to be read and applied.
    static func readUp(_ phone: Phone, mac: ScriptedChiefMac, transcripts: ConversationTranscriptCache, counts: Counts,
                       seeded: Seeded, pages: Int, postersHeld: Int = 0) async throws -> [PageResult] {
        let store = phone.session.store
        var results: [PageResult] = []
        for _ in 0..<pages {
            let oldest = try #require(store.messages.compactMap(\.seq).min())
            let onDevice = try #require(await transcripts.olderStored(phone.key, beforeSeq: oldest, limit: 50), "the phone holds the page above \(oldest)")
            let asked = mac.daemon.count(of: "conversation-history")
            let before = store.messages.count
            counts.lives = 0
            let mainBefore = Self.mainThreadMs()
            store.loadOlder()
            try await waitUntil("the page above \(oldest) to land") { store.messages.count == before + onDevice.messages.count }
            // What the phone's history gave, before the Mac's copy: the page read back from it.
            let landed = Dictionary(uniqueKeysWithValues: onDevice.messages.map { ($0.id, $0) })
            try await waitUntil("the Mac's copy of the page to be asked for") { mac.daemon.count(of: "conversation-history") > asked }
            // The Mac answers at once; its copy is decoded off the main actor and applied after
            // that, which on a busy host outlasted `settle` (it watches the Mac and the store,
            // not the decode): the first page was read before its posters had come.
            if postersHeld > 0 {
                try await waitUntil("the page's \(postersHeld) posters, held by this phone, to show with the Mac's copy") {
                    store.messages.prefix(onDevice.messages.count).count { $0.attachments.first?.video?.poster != nil } == postersHeld
                }
            }
            try await settle(mac, counts)
            let mainMs = Self.mainThreadMs() - mainBefore
            var changed = 0
            var fields: [String] = []
            for (id, was) in landed {
                guard let now = store.message(id: id), stored(now) != stored(was) else { continue }
                changed += 1
                if fields.count < 6 { fields.append("\(id): " + differences(stored(was), stored(now)).joined(separator: "; ")) }
            }
            let page = store.messages.prefix(onDevice.messages.count)
            results.append(PageResult(
                oldest: page.first?.seq ?? 0, messages: page.count,
                attachments: page.reduce(0) { $0 + (seeded.attachments[$1.seq ?? 0] ?? 0) },
                liveChanges: counts.lives, changedMessages: changed, differingFields: fields, mainThreadMs: mainMs,
                postersShown: page.count { $0.attachments.first?.video?.poster != nil },
                photosShown: page.count { $0.attachments.first?.kind == .image && $0.attachments.first?.localData != nil }
            ))
        }
        return results
    }

    static func record(_ name: String, _ value: some Encodable) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let line = String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
        print("CHIEF_DEVICE_PAGE \(name) \(line)")
        Attachment.record(line, named: "chief-device-page-\(name).json")
    }

    // MARK: Tests

    /// The phone holds the page and every attachment's bytes (it has shown them before): the
    /// Mac's copy is the same page, so applying it changes no message and notifies nobody.
    @Test(.timeLimit(.minutes(3))) func theMacsCopyOfAnUnchangedPageChangesNothing() async throws {
        let disk = ChiefAttachmentDiskTests.Disk()
        let folder = FileManager.default.temporaryDirectory.appending(path: "chief-device-page-\(UUID().uuidString)")
        defer {
            disk.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let transcripts = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        transcripts.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        let seeded = Self.seed(mac.daemon, count: 230)
        let kept = disk.launch()
        let scope = try #require(ChiefAttachmentBytes.scope(accountID: "acct_1", macID: "mac-studio"))
        for (hash, data) in seeded.bytes { kept.keep(data, hash: hash, scope: scope) }
        let counts = Counts()
        let phone = try await Self.open(mac, transcripts: transcripts, kept: kept, counts: counts)
        defer { phone.session.store.stop() }
        #expect(phone.syncedMessages == 230)
        try await Self.settle(mac, counts)

        let pages = try await Self.readUp(phone, mac: mac, transcripts: transcripts, counts: counts, seeded: seeded, pages: 3, postersHeld: 5)
        Self.record("unchanged", pages)
        for page in pages {
            #expect(page.messages == 50)
            #expect(page.changedMessages == 0, "the Mac's copy of an unchanged page changed \(page.changedMessages) messages: \(page.differingFields)")
            // Five photos a page, each drawn from the phone's disk with its row. A video's poster
            // comes with the Mac's copy (the phone's history keeps none): the five of a page show
            // in one change of the transcript, and nothing else changes it.
            #expect(page.photosShown == 5)
            #expect(page.postersShown == 5, "the posters this phone holds show once the Mac's copy names them")
            #expect(page.liveChanges <= 1, "the Mac's copy of an unchanged page changed the transcript \(page.liveChanges) times")
        }
    }

    /// The phone holds the page but none of its attachments' bytes (a first visit): each photo
    /// and each poster shows when it is read, one change of the transcript for each and no more,
    /// and no other message of the page changes.
    @Test(.timeLimit(.minutes(3))) func aFirstVisitChangesOnlyTheMessagesWhoseBytesArrive() async throws {
        let disk = ChiefAttachmentDiskTests.Disk()
        let folder = FileManager.default.temporaryDirectory.appending(path: "chief-device-page-\(UUID().uuidString)")
        defer {
            disk.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let transcripts = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        transcripts.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        let seeded = Self.seed(mac.daemon, count: 530)
        let counts = Counts()
        let phone = try await Self.open(mac, transcripts: transcripts, kept: disk.launch(), counts: counts)
        defer { phone.session.store.stop() }
        #expect(phone.syncedMessages == 530)
        struct Sync: Encodable {
            var messages: Int
            var storeChanges: [String]
            var questionChanges: Int
            /// The main thread's own running time while 530 messages were read into the phone.
            var mainThreadMs: Double
        }
        Self.record("sync", Sync(messages: phone.syncedMessages, storeChanges: phone.changesWhileSyncing,
                                 questionChanges: phone.questionChangesWhileSyncing, mainThreadMs: phone.mainMsWhileSyncing))
        // The sync reads pages nobody draws: it tells the transcript nothing.
        #expect(phone.changesWhileSyncing.filter { $0.hasPrefix("prepended") || $0.hasPrefix("reset") }.isEmpty)
        try await Self.settle(mac, counts)

        let pages = try await Self.readUp(phone, mac: mac, transcripts: transcripts, counts: counts, seeded: seeded, pages: 3)
        Self.record("first-visit", pages)
        for page in pages {
            #expect(page.messages == 50)
            #expect(page.attachments == 10)
            #expect(page.changedMessages == 0, "a message with no bytes to read changed: \(page.differingFields)")
            // One for each attachment read, and one for the Mac's copy of the page.
            #expect(page.liveChanges <= page.attachments + 1, "\(page.liveChanges) changes of the transcript for \(page.attachments) attachments read")
            #expect(page.photosShown == 5, "every photo of the page shows once it is read")
            #expect(page.postersShown == 5, "every video of the page shows its poster once it is read")
        }

        // What decoding one page of the Mac's reply costs, and where it runs.
        struct Decode: Encodable {
            var historyRoundTripMs: [Double]
            var wireDecode50Ms: [Double]
            /// The main thread's own running time while the backend read and decoded 20 pages.
            var mainThreadMsFor20Pages: Double
        }
        let clock = ContinuousClock()
        var trips: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            _ = try await phone.backend.history(beforeSeq: 331, limit: 50)
            trips.append(Self.ms(clock.now - start))
        }
        let wire = ChiefWire(identity: .standard)
        let objects: [[String: Any]] = (281...330).map { seq in
            ["id": "msg_\(seq)", "conversation": "conv_chief", "seq": seq, "author": "agent_mux", "created_at": Self.sent(seq),
             "parts": [["type": "text", "text": Self.report(seq, table: seq % 2 == 0)]], "reactions": []]
        }
        var decodes: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            for object in objects { _ = wire.message(object, peerReadSeq: 530) }
            decodes.append(Self.ms(clock.now - start))
        }
        let threadsBefore = phone.backend.core.decodeThreads.withLock { $0 }
        let mainBefore = Self.mainThreadMs()
        for _ in 0..<20 { _ = try await phone.backend.history(beforeSeq: 331, limit: 50) }
        let mainMs = Self.mainThreadMs() - mainBefore
        let threads = phone.backend.core.decodeThreads.withLock { $0 }
        Self.record("decode", Decode(historyRoundTripMs: trips, wireDecode50Ms: decodes, mainThreadMsFor20Pages: mainMs))
        // The pages are decoded off the main thread: each message of the twenty pages is decoded,
        // and none of them on it. Counted where they decode, not timed: the main thread's running
        // time is shared with every other @MainActor suite of the run, so a time read here measured
        // them too (54 ms for 20 pages against 47 ms to decode one, under a whole kit's load). The
        // time itself is `twentyPagesCostTheMainThreadLessThanOneCostsToDecode`, run alone.
        #expect(threads.all - threadsBefore.all >= 20 * 50, "the 20 pages decoded \(threads.all - threadsBefore.all) messages")
        #expect(threads.onMain == 0, "decoding the Mac's pages ran on the main thread: \(threads.onMain) of \(threads.all) messages")
    }

    /// The pages are decoded off the main thread: twenty of them cost it less than one costs to
    /// decode (its own share is 20 resumptions of this test).
    static func expectTwentyPagesCostTheMainThreadLessThanOneDecode(_ phone: Phone) async throws {
        let wire = ChiefWire(identity: .standard)
        let objects: [[String: Any]] = (281...330).map { seq in
            ["id": "msg_\(seq)", "conversation": "conv_chief", "seq": seq, "author": "agent_mux", "created_at": Self.sent(seq),
             "parts": [["type": "text", "text": Self.report(seq, table: seq % 2 == 0)]], "reactions": []]
        }
        let clock = ContinuousClock()
        var decodes: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            for object in objects { _ = wire.message(object, peerReadSeq: 530) }
            decodes.append(Self.ms(clock.now - start))
        }
        let mainBefore = Self.mainThreadMs()
        for _ in 0..<20 { _ = try await phone.backend.history(beforeSeq: 331, limit: 50) }
        let mainMs = Self.mainThreadMs() - mainBefore
        #expect(mainMs < (decodes.min() ?? 0), "decoding the Mac's pages ran on the main thread: \(mainMs) ms for 20 pages, \(decodes) ms to decode one")
    }

    /// The main thread's own running time so far, in ms (called on it).
    static func mainThreadMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000
    }

    static func ms(_ duration: Duration) -> Double {
        (Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 * 10).rounded() / 10
    }
}
