#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto  // swift-crypto, the Linux shape
#endif
import Foundation
#if canImport(os)
import os
#endif

/// The newest messages of a conversation as this device last saw them, so a store built again
/// (the app back from the background, a relaunch, a reconnect) shows them at once instead of a
/// spinner, the way Messages and WhatsApp keep a chat on the phone. The server's newest page
/// replaces them as soon as it arrives (`ConversationStore.applyNewest`).
public struct ConversationTranscriptSnapshot: Sendable, Hashable, Codable {
    public var info: ConversationInfo?
    public var meID: String?
    /// Acknowledged messages, oldest first, at most `ConversationTranscriptCache.limit`.
    public var messages: [ConversationMessage]

    public init(info: ConversationInfo?, meID: String?, messages: [ConversationMessage]) {
        self.info = info
        self.meID = meID
        self.messages = messages
    }
}

/// Every conversation's history on this device, in one SQLite database per account
/// (`ConversationHistoryDatabase`, Application Support, readable after first unlock, not in
/// backups): what the stores read and what ``sync(_:pageSize:fetch:)`` backfilled. A store built
/// again shows the newest ``limit`` messages at once (from memory in the same run, else read off
/// the main thread), and with no network it pages older ones from here (`ConversationStore.loadOlder`).
///
/// Account isolation: ``activate(account:)`` picks the account's own file; another account's
/// rows are never read, and a read or sync begun for one account never lands after a switch.
/// Sign-out deletes every file (``removeAll()``). Disk work runs in order on one utility queue.
public final class ConversationTranscriptCache: @unchecked Sendable {
    /// Messages a store shows at once from here; older ones page in as the reader scrolls up.
    public static let limit = 200
    /// Bytes the history database may hold before a write trims it: the conversations written
    /// longest ago lose their oldest messages first, never the newest `limit` of any one (the
    /// user, 2026-11-09: "chats preserved on disk up to a storage limit, latest kept").
    public static let byteLimit = 256 * 1024 * 1024

    public let directory: URL
    public let limit: Int
    public let byteLimit: Int
    let queue = DispatchQueue(label: "dev.cmux.conversation.transcript-cache", qos: .utility)
    /// How long a write waits for newer changes (a streamed reply changes the transcript many
    /// times a second): one write per key per `writeDelay`, of what changed since the last.
    let writeDelay: DispatchTimeInterval

    /// Which account the cache serves now, and a counter that bumps on every switch and on
    /// sign-out: work started under an older one is dropped. Read on the queue too.
    struct Scope: Sendable, Equatable {
        var account: String?
        var generation: Int
    }
    private let scopeLock = OSAllocatedUnfairLock(initialState: Scope(account: nil, generation: 0))
    var scope: Scope { scopeLock.withLock { $0 } }

    /// What a store saved and the queue has not written yet, by account and key.
    struct PendingWrite {
        var account: String?
        var generation: Int
        var key: String
        /// The conversation's title, participants and my id, when a save carries them (nil
        /// leaves what is stored).
        var head: (info: ConversationInfo?, meID: String?)?
        var changed: [String: ConversationMessage] = [:]
        var deleted: Set<String> = []
        /// Each stretch of the conversation the store held without a gap: its window, and the
        /// newest messages it keeps aside while the window sits far up in history.
        var windows: [ClosedRange<Int>] = []
        var reachedStart = false
    }
    private let pending = OSAllocatedUnfairLock(initialState: [String: PendingWrite]())
    /// The generation of the last ``removeAll()``: a write made before it never lands.
    private let removedGeneration = OSAllocatedUnfairLock(initialState: 0)

    /// This run's snapshots by key. Main actor only.
    @MainActor private var memory: [String: ConversationTranscriptSnapshot] = [:]
    /// What each key's last save wrote, by message id: the next save writes only what changed.
    @MainActor private var written: [String: [String: ConversationMessage]] = [:]
    /// Ids each key's saves already deleted for me.
    @MainActor private var deletedWritten: [String: Set<String>] = [:]

    /// The open database and the account it is for. Queue only.
    private var database: ConversationHistoryDatabase?
    private var databaseAccount: String??

    public init(directory: URL, limit: Int = ConversationTranscriptCache.limit, byteLimit: Int = ConversationTranscriptCache.byteLimit,
                writeDelay: DispatchTimeInterval = .seconds(1)) {
        self.directory = directory
        self.limit = limit
        self.byteLimit = byteLimit
        self.writeDelay = writeDelay
    }

    /// The cache in Application Support/`name`. `replacing` names folders an older build kept
    /// conversations in (the JSON files of the first kept-transcript build): they are removed.
    public static func inApplicationSupport(_ name: String, replacing legacy: [String] = []) -> ConversationTranscriptCache {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let cache = ConversationTranscriptCache(directory: base.appending(path: name, directoryHint: .isDirectory))
        if !legacy.isEmpty {
            cache.queue.async {
                for folder in legacy { try? FileManager.default.removeItem(at: base.appending(path: folder, directoryHint: .isDirectory)) }
            }
        }
        return cache
    }

    // MARK: Account

    /// The account whose history the cache reads and writes from now on (nil: signed out, a
    /// device-only file). Kept rows of the previous account leave memory at once.
    @MainActor public func activate(account: String?) {
        guard scope.account != account else { return }
        scopeLock.withLock { $0 = Scope(account: account, generation: $0.generation + 1) }
        // What the previous account saved goes to its own file now, before any read for the
        // next account (or for it again) runs on the queue.
        queue.async { [self] in
            for slot in pending.withLock({ Array($0.keys) }) { write(slot) }
        }
        memory = [:]
        written = [:]
        deletedWritten = [:]
    }

    /// The account the cache serves now.
    @MainActor public var account: String? { scope.account }

    // MARK: Reads

    #if DEBUG
    /// Messages the cache holds in memory across every key (snapshots and the last-written
    /// copies): the conversation bench checks it stays bounded.
    @MainActor public var heldMessageCount: Int {
        memory.values.reduce(0) { $0 + $1.messages.count } + written.values.reduce(0) { $0 + $1.count }
    }
    #endif

    /// The snapshot for `key` read or written this run, without touching the disk.
    @MainActor public func cached(_ key: String) -> ConversationTranscriptSnapshot? { memory[key] }

    /// The snapshot for `key`: from memory, else read from disk off the main thread.
    @MainActor public func load(_ key: String) async -> ConversationTranscriptSnapshot? {
        if let held = memory[key] { return held }
        let started = scope, limit = limit
        let read: ConversationTranscriptSnapshot? = try? await run(started) { db in
            let messages = try db.newest(key, limit: limit)
            let head = try db.info(key)
            guard !messages.isEmpty || head != nil else { return nil }
            return ConversationTranscriptSnapshot(info: head?.info, meID: head?.meID, messages: messages)
        }
        guard started == scope else { return nil }
        // A save during the read is newer than what was on disk.
        if let held = memory[key] { return held }
        if let read { memory[key] = read }
        return read
    }

    /// Up to `limit` stored messages older than `beforeSeq`, oldest first, as a history page:
    /// what a store shows with no server page (offline, or still connecting). Online, older
    /// pages come from the server, which has edits and unsends made while the phone was away.
    /// Nil after an account switch or a failed read.
    @MainActor public func older(_ key: String, beforeSeq: Int, limit: Int) async -> ConversationHistoryPage? {
        let started = scope
        let page: ConversationHistoryPage? = try? await run(started) { db in
            let rows = try db.older(key, beforeSeq: beforeSeq, limit: limit)
            return ConversationHistoryPage(messages: rows, hasMore: rows.count == limit)
        }
        guard started == scope else { return nil }
        return page
    }

    /// Up to `limit` stored messages older than `beforeSeq`, oldest first, when the device holds
    /// them in the stretch it stores without a gap and that stretch reaches `beforeSeq`: the page
    /// above a window, there with no wait for the server (``sync(_:pageSize:fetch:)`` stores a
    /// conversation's whole history). The store then reads the server's copy of the same page
    /// behind it (`ConversationStore.loadOlder`), for what changed while the phone was away. Nil
    /// when the device does not hold the page (the server has it), after an account switch or a
    /// failed read.
    @MainActor public func olderStored(_ key: String, beforeSeq: Int, limit: Int) async -> ConversationHistoryPage? {
        let started = scope
        let slot = Self.slot(account: started.account, key: key)
        let page: ConversationHistoryPage?? = try? await run(started) { [self] db in
            // What the store saved a moment ago is part of the answer.
            write(slot)
            guard let range = try db.syncedRange(key), beforeSeq > range.oldestSeq, beforeSeq <= range.newestSeq + 1 else { return nil }
            let rows = try db.older(key, beforeSeq: beforeSeq, limit: limit).filter { ($0.seq ?? .min) >= range.oldestSeq }
            guard let first = rows.first?.seq else { return nil }
            // More above: on the device, or on the server when the stretch stops short of the
            // conversation's first message.
            return ConversationHistoryPage(messages: rows, hasMore: first > range.oldestSeq || !range.complete)
        }
        guard started == scope, let page else { return nil }
        return page
    }

    /// Up to `limit` stored messages newer than `afterSeq`, oldest first: the page below a window
    /// that sits far up in history, read from the device. Only messages inside the stretch the
    /// device holds without a gap are returned, so the page continues the window exactly; empty
    /// when `afterSeq` is outside that stretch (the server has the page). Nil after an account
    /// switch or a failed read.
    @MainActor public func newer(_ key: String, afterSeq: Int, limit: Int) async -> [ConversationMessage]? {
        let started = scope
        let slot = Self.slot(account: started.account, key: key)
        let rows: [ConversationMessage]? = try? await run(started) { [self] db in
            // What the store saved a moment ago is part of the answer.
            write(slot)
            guard let range = try db.syncedRange(key), afterSeq >= range.oldestSeq - 1, afterSeq < range.newestSeq else { return [] }
            return try db.newer(key, afterSeq: afterSeq, limit: limit).filter { ($0.seq ?? .max) <= range.newestSeq }
        }
        guard started == scope else { return nil }
        return rows
    }

    /// How much of `key` is stored without gaps (tests, diagnostics).
    public func syncedRange(_ key: String) async -> ConversationHistoryRange? {
        try? await run(scope) { try $0.syncedRange(key) }
    }

    /// What a transcript measured of `key` for its scroll indicator, with how far back the
    /// phone's history of it goes. Nil when neither is stored, after an account switch or a
    /// failed read.
    public func scrollKnob(_ key: String) async -> ConversationStoredScrollKnob? {
        try? await run(scope) { db -> ConversationStoredScrollKnob? in
            let range = try db.syncedRange(key)
            guard var knob = try db.scrollKnob(key) else {
                return range.map { ConversationStoredScrollKnob(layout: "", base: 0, estimate: 0, heights: [], range: $0) }
            }
            knob.range = range
            return knob
        }
    }

    /// Stores what a transcript measured of `key` (the last write wins).
    public func saveScrollKnob(_ key: String, _ knob: ConversationStoredScrollKnob) {
        let scope = scope
        Task { try? await run(scope) { try $0.writeScrollKnob(key, knob) } }
    }

    /// How many messages of `key` are stored (tests, diagnostics).
    public func storedCount(_ key: String) async -> Int {
        (try? await run(scope) { try $0.count(key) }) ?? 0
    }

    // MARK: Writes

    /// Keeps the store's transcript for `key`: the newest `limit` in memory now, and every
    /// acknowledged message that changed since the last save on disk, on the queue. Sends not yet
    /// acknowledged, Send Later rows and image bytes are not kept (a send the store never confirmed
    /// lives only in that store). `deleted`: rows deleted for me, which leave the disk for good. `reachedStart`:
    /// the store holds the conversation's first message, so its history is stored whole.
    /// `newest`: the conversation's newest messages when `messages` (the store's window) sits far
    /// up in history and no longer reaches them; they are the snapshot then, and are stored too.
    /// `unchangedPrefix`: how many leading `messages` are as the last save of this key saw them
    /// (the store's journal knows), and `unchangedSuffix`: how many at the end are (a page that
    /// landed above them moved them, and changed none), so a save costs what changed, not the
    /// window.
    ///
    /// What the cache remembers of its writes follows the store's window, not the
    /// conversation's length: copies of messages that left the window are let go.
    @MainActor public func save(_ key: String, info: ConversationInfo?, meID: String?, messages: [ConversationMessage],
                                newest: [ConversationMessage] = [], deleted: Set<String> = [], reachedStart: Bool = false,
                                unchangedPrefix: Int = 0, unchangedSuffix: Int = 0) {
        let snapshot = Self.snapshot(info: info, meID: meID, messages: newest.isEmpty ? messages : newest, limit: limit)
        // Taken out while it changes: a second reference to it here made the first write below
        // copy every remembered message (a window of 1,500, on each save: a quarter of the
        // save's time, Chief bench 2026-12-10).
        var held = written.removeValue(forKey: key) ?? [:]
        // Nothing remembered (a first save, an account change): every message is compared.
        let from = held.isEmpty ? 0 : min(max(0, unchangedPrefix), messages.count)
        let upTo = held.isEmpty ? messages.count : max(from, messages.count - max(0, unchangedSuffix))
        var changed: [String: ConversationMessage] = [:]
        for stretch in [messages[from..<upTo], newest[...]] {
            for message in stretch where message.seq != nil && !message.isScheduled {
                let stored = ConversationHistoryDatabase.stored(message)
                if held[stored.id] != stored {
                    held[stored.id] = stored
                    changed[stored.id] = stored
                }
            }
        }
        // Each stretch ascends by number: its ends give the range it holds without a gap.
        var windows: [ClosedRange<Int>] = []
        for stretch in [messages, newest] {
            guard let low = stretch.first(where: { $0.seq != nil && !$0.isScheduled })?.seq,
                  let high = stretch.last(where: { $0.seq != nil && !$0.isScheduled })?.seq, low <= high else { continue }
            windows.append(low...high)
        }
        let newlyDeleted = deleted.subtracting(deletedWritten[key] ?? [])
        for id in newlyDeleted { held[id] = nil }
        deletedWritten[key, default: []].formUnion(newlyDeleted)
        // Copies of messages the store no longer holds go, a batch at a time.
        if held.count > messages.count + newest.count + Self.writtenSlack {
            var current = Set<String>()
            current.reserveCapacity(messages.count + newest.count)
            for message in messages { current.insert(message.id) }
            for message in newest { current.insert(message.id) }
            held = held.filter { current.contains($0.key) }
        }
        let infoChanged = memory[key]?.info != info || memory[key]?.meID != meID
        written[key] = held
        memory[key] = snapshot
        guard !changed.isEmpty || !newlyDeleted.isEmpty || infoChanged || reachedStart else { return }
        enqueue(key) { write in
            write.head = (info, meID)
            write.changed.merge(changed) { $1 }
            for id in newlyDeleted { write.changed[id] = nil }
            write.deleted.formUnion(newlyDeleted)
            // Every stretch saved since the last write had no gap and is on its way to the disk
            // with it: they add up (a window that moved on before the write still counts).
            write.windows = Self.joined(write.windows + windows)
            write.reachedStart = reachedStart
        }
    }

    /// `ranges` with the ones that overlap or touch made one, ascending.
    static func joined(_ ranges: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
        var joined: [ClosedRange<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, range.lowerBound <= last.upperBound + 1 {
                joined[joined.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
        return joined
    }

    /// Stores one acknowledged message the store's window does not hold (an edit or a tapback
    /// for a message below a window that sits far up in history): the page that brings the
    /// message back reads this copy.
    @MainActor public func update(_ key: String, message: ConversationMessage) {
        guard message.seq != nil, !message.isScheduled else { return }
        let stored = ConversationHistoryDatabase.stored(message)
        enqueue(key) { $0.changed[stored.id] = stored }
    }

    /// Adds to what waits to be written for `key`, and schedules the write when none waits.
    @MainActor private func enqueue(_ key: String, _ change: (inout PendingWrite) -> Void) {
        let current = scope, account = current.account
        let slot = Self.slot(account: account, key: key)
        let waiting = pending.withLockUnchecked { pending in
            let waiting = pending[slot] != nil
            var write = pending[slot] ?? PendingWrite(account: account, generation: current.generation, key: key)
            change(&write)
            pending[slot] = write
            return waiting
        }
        guard !waiting else { return }
        queue.asyncAfter(deadline: .now() + writeDelay) { [self] in write(slot) }
    }

    /// How many copies of messages that left the store's window the cache remembers before it
    /// lets them go (letting go walks the window, so it is done in batches).
    public static let writtenSlack = 256

    private static func slot(account: String?, key: String) -> String { "\(account ?? "")\u{1F}\(key)" }

    /// Writes what waits under `slot`, if anything (on the queue).
    private func write(_ slot: String) {
        guard let write = pending.withLock({ $0.removeValue(forKey: slot) }),
              write.generation >= removedGeneration.withLock({ $0 }),
              let db = try? database(for: write.account) else { return }
        // Each stretch has no gap: it widens the synced range it overlaps (or starts one). The
        // newest stretch goes first, so with nothing stored the range starts at the newest
        // messages (stretches that touch were joined, so one pass finds every one that widens it).
        var range: ConversationHistoryDatabase.SyncedRange?? = nil
        var current = try? db.syncedRange(write.key)
        for window in write.windows.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            if let held = current, window.lowerBound <= held.newestSeq + 1, window.upperBound >= held.oldestSeq - 1 {
                let oldest = min(held.oldestSeq, window.lowerBound)
                current = .init(oldestSeq: oldest, newestSeq: max(held.newestSeq, window.upperBound),
                                complete: held.complete || (write.reachedStart && oldest == window.lowerBound))
                range = .some(current)
            } else if current == nil {
                current = .init(oldestSeq: window.lowerBound, newestSeq: window.upperBound, complete: write.reachedStart)
                range = .some(current)
            }
        }
        // No head: the stored title, participants and my id stay as they are.
        let info: ConversationInfo?? = write.head.map(\.info)
        let meID: String?? = write.head.map(\.meID)
        try? db.write(write.key, messages: Array(write.changed.values), info: info, meID: meID, range: range,
                      deleting: write.deleted)
        try? db.trim(to: byteLimit, keepingNewest: limit)
    }

    /// Deletes the files of `directory` written longest ago until the rest fit in `byteLimit`
    /// bytes, never `keeping` (the file just written). Runs on the caller's queue, never the main
    /// thread. The other on-disk caches with a total limit use it (Home rows, agent transcripts).
    public static func trim(_ directory: URL, to byteLimit: Int, keeping: URL?) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                       options: [.skipsHiddenFiles]) else { return }
        let kept = keeping?.standardizedFileURL.path(percentEncoded: false)
        var total = 0
        var candidates: [(url: URL, size: Int, date: Date)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            total += size
            if url.standardizedFileURL.path(percentEncoded: false) != kept {
                candidates.append((url, size, values.contentModificationDate ?? .distantPast))
            }
        }
        guard total > byteLimit else { return }
        for candidate in candidates.sorted(by: { $0.date < $1.date }) {
            guard total > byteLimit else { break }
            if (try? FileManager.default.removeItem(at: candidate.url)) != nil { total -= candidate.size }
        }
    }

    /// Sign-out: every kept conversation of every account leaves this device. Writes not yet
    /// made are dropped now; the files go on the queue, after any write already running.
    @MainActor public func removeAll() {
        memory = [:]
        written = [:]
        deletedWritten = [:]
        // Signed out: nothing is read or written for the account that was active.
        let generation = scopeLock.withLock { scope -> Int in
            scope = Scope(account: nil, generation: scope.generation + 1)
            return scope.generation
        }
        removedGeneration.withLock { $0 = generation }
        pending.withLock { $0 = [:] }
        queue.async { [self] in
            database = nil
            databaseAccount = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Makes every waiting write now and returns once the queue is done (tests, never main-thread code).
    public func flush() {
        queue.sync {
            for slot in pending.withLock({ Array($0.keys) }) { write(slot) }
        }
    }

    // MARK: Queue

    /// Runs `body` on the queue against `scope`'s database; throws `CancellationError` when the
    /// account changed or signed out since `scope` was read.
    func run<T: Sendable>(_ scope: Scope, _ body: @escaping @Sendable (ConversationHistoryDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard self.scope == scope else { return continuation.resume(throwing: CancellationError()) }
                continuation.resume(with: Result { try body(try database(for: scope.account)) })
            }
        }
    }

    /// The database of `account`, opened (created) on first use. Queue only.
    private func database(for account: String?) throws -> ConversationHistoryDatabase {
        if let database, databaseAccount == .some(account) { return database }
        var folder = directory
        if !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            // Kept messages are a copy of the server's: not in device backups.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
        database = nil
        let opened = try ConversationHistoryDatabase(url: directory.appending(path: Self.fileName(account: account)))
        database = opened
        databaseAccount = .some(account)
        return opened
    }

    /// One file per account, named by a hash so no account id is on disk in clear.
    static func fileName(account: String?) -> String {
        guard let account else { return "history-signed-out.sqlite" }
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return "history-\(digest.prefix(32)).sqlite"
    }

    nonisolated static func snapshot(info: ConversationInfo?, meID: String?, messages: [ConversationMessage], limit: Int) -> ConversationTranscriptSnapshot {
        // From the end: a long transcript (older pages loaded) is not walked whole.
        let kept = messages.lazy.filter { $0.seq != nil && !$0.isScheduled }.suffix(limit).map(ConversationHistoryDatabase.stored)
        return ConversationTranscriptSnapshot(info: info, meID: meID, messages: Array(kept))
    }
}
