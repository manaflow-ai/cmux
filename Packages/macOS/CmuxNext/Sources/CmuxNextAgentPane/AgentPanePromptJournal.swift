public import Foundation
import os
import CmuxNextCompat

/// The prompts the person sent from an agent pane that acpmux has not acknowledged yet, kept in a
/// file so they outlive the app: a crash, a quit or an update relaunch between the send and
/// acpmux's acknowledgement no longer loses the prompt. The pane cannot keep them itself: its web
/// data store does not survive a relaunch (``AgentPaneView``'s shared store is non-persistent).
///
/// - The relay records a `session/prompt` after every page rule passed it and before it goes out
///   (``AgentPaneTransport``), and forgets it at acpmux's `_acpmux/prompt_accepted` for its
///   promptId or at the reply to its request (a result, a `duplicate` or an error).
/// - Entries of an earlier run, and those of a connection the host closed, are left over: the next
///   connection to the same daemon on this Mac claims them and sends each again, once, with
///   `_meta.acpmux.resend` and the same promptId (``claimLeftovers(daemon:owner:)``). acpmux runs a
///   prompt id at most once: its ledger and its session log answer one it has seen as `duplicate`.
/// - A connection the daemon closed while the app runs drops the prompts its page sent: the pane
///   shows each as not sent, with Retry, so the pane owns them from then on.
/// - An entry older than ``maximumAge`` is dropped, never sent. All newer entries are kept so a
///   prompt of any size or a burst of prompts cannot disappear during a restart.
///
/// The host sends again only what it recorded from a frame the page rules let through; the page
/// can never set `resend` itself (``AcpmuxPaneMethods/knownParams``). The pane's Retry sends a
/// prompt again under its promptId: the relay marks that a resend when it sent the id to the same
/// daemon before in this run (``record(daemon:promptId:owner:_:)``). Chats on another machine are
/// not kept (their daemon is not this Mac's). The file is read once and written in order, never
/// on the main thread; a record is on disk before its frame is sent.
public nonisolated final class AgentPanePromptJournal: Sendable {
    /// How long a prompt may wait for its send again; an older one is dropped.
    public static let maximumAge: TimeInterval = 24 * 60 * 60
    static let fileName = "agent-pane-unsent-prompts.json"

    /// The app's journal: `<Application Support>/<bundle id>/agent-pane-unsent-prompts.json`. Nil
    /// outside an app bundle (package tests, tools), so they never write the app's file.
    public static let shared: AgentPanePromptJournal? = {
        guard Bundle.main.bundleURL.pathExtension == "app", let bundle = Bundle.main.bundleIdentifier, !bundle.isEmpty else { return nil }
        return AgentPanePromptJournal(url: NextSupport.applicationSupportDirectory().appending(path: bundle).appending(path: fileName))
    }()

    /// One prompt waiting for acpmux's acknowledgement.
    nonisolated struct Entry: Codable, Sendable, Equatable {
        /// The acpmux unix socket the prompt went to: its daemon, across that daemon's restarts.
        var daemon: String
        var sessionId: String
        var promptId: String
        /// The frame's params as the relay sent them (the fresh serialization of the checked frame).
        var params: String
        var at: Date
    }

    nonisolated struct PendingTrust: Codable, Sendable, Equatable {
        var daemon: String
        var folder: String
    }

    private nonisolated struct Document: Codable {
        var version = 2
        var entries: [Entry]
        var pendingTrust: [PendingTrust]

        init(entries: [Entry], pendingTrust: [PendingTrust]) {
            self.entries = entries
            self.pendingTrust = pendingTrust
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            entries = try values.decode([Entry].self, forKey: .entries)
            pendingTrust = try values.decodeIfPresent([PendingTrust].self, forKey: .pendingTrust) ?? []
        }
    }

    /// Who holds an entry in this run: the connection (its relay's token) whose page sent it, or
    /// the one that sends it again. An entry nobody holds is left over.
    private nonisolated enum Holder: Equatable {
        case page(UUID)
        case resend(UUID)

        var owner: UUID {
            switch self {
            case .page(let owner), .resend(let owner): owner
            }
        }
    }

    private nonisolated struct State {
        var loaded = false
        var entries: [Entry] = []
        var pendingTrust: [PendingTrust] = []
        var holders: [String: Holder] = [:]
        /// Connections that ended: they record and claim nothing more.
        var ended: Set<UUID> = []
        /// The daemon and promptId of each prompt the relay sent in this run (never on disk). Never
        /// trimmed: a failed row keeps its Retry for the whole run, and a forgotten id would go
        /// unmarked. One person's prompts in one run stay small.
        var sent: Set<String> = []
        var generation = 0
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.prompt-journal")
    let url: URL
    let now: @Sendable () -> Date
    private let state = Mutex(State())
    /// The newest generation on disk; a write of an older one is skipped.
    private let written = Mutex(0)
    /// The journal on disk could not be read and could not be moved aside yet: nothing is written
    /// over it until a move works.
    private let unreadableKept = Mutex(false)
    /// Every write of the file runs on this queue, in order: a coalesced one and a durable one never
    /// interleave, so an older snapshot never lands over a newer one.
    private let queue: DispatchQueue
    private let onQueue = DispatchSpecificKey<Bool>()
    /// The changes nobody waits on (an acknowledgement's forget, expired entries dropped at a claim): one write per burst, off the caller's thread. Before, each was
    /// a whole-file atomic write on the thread that delivered acpmux's reply.
    let writer: CoalescingFileWriter

    /// The prompts no agent took yet, by chat, beside this file: the ones this journal forgets at a
    /// refusal or another answer stay there until an agent takes them or the person removes them.
    public let unsentPrompts: AgentPaneUnsentPrompts

    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.now = now
        let queue = DispatchQueue(label: "com.cmuxterm.app.next.agent-pane.prompt-journal", qos: .utility)
        queue.setSpecific(key: onQueue, value: true)
        self.queue = queue
        writer = CoalescingFileWriter(queue: queue)
        unsentPrompts = AgentPaneUnsentPrompts(directory: url.deletingLastPathComponent(), now: now)
    }

    private static func key(_ daemon: String, _ promptId: String) -> String { daemon + "\u{0}" + promptId }

    /// The record of a prompt did not reach the disk (an unwritable folder, a full disk, an
    /// unreadable journal not set aside yet): nothing of it is kept, and the caller does not send
    /// the prompt.
    struct NotWritten: Error {}

    /// Runs while a record writes, before its file write (tests: a change made meanwhile).
    let whileRecordWrites = Mutex<(@Sendable () -> Void)?>(nil)
    /// Runs after a record's file write, before the journal as it is now is written (tests).
    let afterRecordWrite = Mutex<(@Sendable () -> Void)?>(nil)

    /// Records a prompt the page sent on connection `owner`, on disk before it returns. Call off
    /// the main thread. False only when the connection has already ended. Throws when it could not
    /// be written: the journal is left as it was, an earlier record of the same prompt (the pane's
    /// Retry) included, so nothing that is not on disk is ever sent.
    func record(_ entry: Entry, owner: UUID) throws(NotWritten) -> Bool {
        try record(daemon: entry.daemon, promptId: entry.promptId, owner: owner) { _ in entry } ?? false
    }

    /// ``record(_:owner:)`` for the relay: `build` is told whether prompt `promptId` went to
    /// `daemon` before in this run (the pane's Retry, which goes as a resend) and returns its entry,
    /// nil when it does not go. The prompt is marked sent once it goes (kept, or its connection
    /// ended), never when its record was not written. Records run one at a time on the file queue.
    func record(daemon: String, promptId: String, owner: UUID,
                _ build: (_ sentBefore: Bool) -> Entry?) throws(NotWritten) -> Bool? {
        if DispatchQueue.getSpecific(key: onQueue) == true {
            return try recordOnQueue(daemon: daemon, promptId: promptId, owner: owner, build)
        }
        // concurrency-allow: a durable journal write (a prompt on disk before it goes), already off the main
        // thread; the queue serializes it after the coalesced writes, which run no longer than one write each
        let result: Result<Bool?, NotWritten> = queue.blockingSync {
            do throws(NotWritten) {
                return .success(try recordOnQueue(daemon: daemon, promptId: promptId, owner: owner, build))
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    private func recordOnQueue(daemon: String, promptId: String, owner: UUID,
                               _ build: (_ sentBefore: Bool) -> Entry?) throws(NotWritten) -> Bool? {
        let key = Self.key(daemon, promptId)
        guard let entry = build(state.withLock { $0.sent.contains(key) }) else { return nil }
        // What the journal would hold with the record; the state is not changed until it is on disk.
        let proposed = state.withLock { state -> (entries: [Entry], pendingTrust: [PendingTrust])? in
            load(&state)
            guard !state.ended.contains(owner) else {
                state.sent.insert(key)
                return nil
            }
            var with = state
            Self.apply(entry, owner: owner, to: &with)
            return (with.entries, with.pendingTrust)
        }
        guard let proposed else { return false }
        whileRecordWrites.withLock { $0 }?()
        guard writeFile(proposed.entries, pendingTrust: proposed.pendingTrust) else { throw NotWritten() }
        afterRecordWrite.withLock { $0 }?()
        // On disk: it goes into the state as it is now (changes may have come in meanwhile).
        let (generation, entries, pendingTrust, kept) = state.withLock { state in
            state.sent.insert(key)
            let kept = !state.ended.contains(owner)
            if kept { Self.apply(entry, owner: owner, to: &state) }
            state.generation += 1
            return (state.generation, state.entries, state.pendingTrust, kept)
        }
        if entries == proposed.entries && pendingTrust == proposed.pendingTrust {
            // Older coalesced writes still queued would drop the record from the file.
            written.withLock { $0 = max($0, generation) }
        } else if !write(entries, pendingTrust: pendingTrust, generation: generation) {
            // The file holds the record; older queued writes (without it) are skipped, and the
            // journal as it is now goes in the next coalesced write.
            written.withLock { $0 = max($0, generation - 1) }
            queueWrite(entries, pendingTrust: pendingTrust, generation: generation)
        }
        return kept
    }

    /// The record of `entry` from connection `owner`: it replaces an earlier one of the same prompt.
    private static func apply(_ entry: Entry, owner: UUID, to state: inout State) {
        let key = key(entry.daemon, entry.promptId)
        state.entries.removeAll { Self.key($0.daemon, $0.promptId) == key }
        state.entries.append(entry)
        state.holders[key] = .page(owner)
    }

    /// Trust I/O uses the journal's file queue, never the main actor or cooperative task pool.
    func trustIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work()) } }
    }

    /// Persists a folder whose trust write must complete before journal replay. An empty daemon is
    /// used when a native picker completed before this pane had opened its socket; the next local
    /// connection adopts that barrier.
    func recordPendingTrust(daemon: String?, folder: String) -> Bool {
        let key = daemon ?? ""
        return change { state in
            if !key.isEmpty { state.pendingTrust.removeAll { $0.daemon.isEmpty && $0.folder == folder } }
            if !state.pendingTrust.contains(where: { $0.daemon == key && $0.folder == folder }) {
                state.pendingTrust.append(PendingTrust(daemon: key, folder: folder))
            }
            return true // Retry persistence even if a previous write failed.
        }
    }

    /// The first local connection claims picks made before a daemon was known, durably.
    func bindPreOpenTrust(daemon: String) -> Bool {
        change { state in
            guard !state.pendingTrust.isEmpty else { return false }
            for index in state.pendingTrust.indices where state.pendingTrust[index].daemon.isEmpty {
                state.pendingTrust[index].daemon = daemon
            }
            return true
        }
    }

    /// Pending trust barriers for a local daemon, including a pre-open native pick.
    func pendingTrustFolders(daemon: String) -> [String] {
        state.withLock { state in
            load(&state)
            return state.pendingTrust.filter { $0.daemon.isEmpty || $0.daemon == daemon }.map(\.folder)
        }
    }

    /// Clears a barrier only after acpmux acknowledged the trust write.
    func clearPendingTrust(daemon: String?, folder: String) {
        let key = daemon ?? ""
        change { state in
            let before = state.pendingTrust.count
            state.pendingTrust.removeAll { $0.folder == folder && $0.daemon == key }
            return state.pendingTrust.count != before
        }
    }

    /// acpmux acknowledged or answered the prompt, or it never went: it is not sent again. Written
    /// in the next coalesced write, never on the caller's thread; a record of the same promptId
    /// after it is a newer generation, so it is never undone. A crash before that write leaves the
    /// prompt in the file: the next run resends it marked `resend`, and acpmux, which has it in the
    /// chat's log, runs it at most once.
    func forget(daemon: String, promptId: String) {
        change(durable: false) { state in
            let key = Self.key(daemon, promptId)
            state.holders[key] = nil
            let before = state.entries.count
            state.entries.removeAll { Self.key($0.daemon, $0.promptId) == key }
            return state.entries.count != before
        }
    }

    /// The left-over prompts for `daemon`, now held by connection `owner`, which sends each again.
    /// Expired ones are dropped. Call off the main thread.
    func claimLeftovers(daemon: String, owner: UUID) -> [Entry] {
        var claimed: [Entry] = []
        // Only expired entries leave the file here; the claim itself is never on disk.
        change(durable: false) { state in
            guard !state.ended.contains(owner) else { return false }
            let cutoff = now().addingTimeInterval(-Self.maximumAge)
            let before = state.entries.count
            state.entries.removeAll { $0.at < cutoff }
            for entry in state.entries where entry.daemon == daemon {
                let key = Self.key(entry.daemon, entry.promptId)
                guard state.holders[key] == nil else { continue }
                state.holders[key] = .resend(owner)
                claimed.append(entry)
            }
            return state.entries.count != before
        }
        return claimed
    }

    /// Whether prompt `promptId` is still kept for `daemon`, unacknowledged and not past
    /// ``maximumAge``: the relay sends a refused resend again only while it is.
    func keeps(daemon: String, promptId: String) -> Bool {
        let cutoff = now().addingTimeInterval(-Self.maximumAge)
        return state.withLock { state in
            load(&state)
            return state.entries.contains { $0.daemon == daemon && $0.promptId == promptId && $0.at >= cutoff }
        }
    }

    /// Claimed prompts connection `owner` did not send after all: left over again.
    func unclaim(_ entries: [Entry], owner: UUID) {
        state.withLock { state in
            for entry in entries where state.holders[Self.key(entry.daemon, entry.promptId)] == .resend(owner) {
                state.holders[Self.key(entry.daemon, entry.promptId)] = nil
            }
        }
    }

    /// Connection `owner` ended: the prompts it held are left over, for the next connection to
    /// send again. Nothing on disk changes.
    func connectionEnded(owner: UUID) {
        state.withLock { state in
            state.ended.insert(owner)
            guard state.loaded else { return }
            for (key, holder) in state.holders where holder.owner == owner {
                state.holders[key] = nil
            }
        }
    }

    /// The prompts kept now (tests).
    func entries() -> [Entry] {
        state.withLock { state in
            load(&state)
            return state.entries
        }
    }

    /// Returns once every queued write so far is on disk (tests).
    func settle() async {
        await writer.settled()
    }

    /// `body` reports mutation; the return value reports persistence success. No mutation is a
    /// successful no-op, so opening an empty journal never fails its trust barrier. A durable change
    /// is on disk before it returns; one that is not is queued on ``writer`` and reports true.
    @discardableResult
    private func change(durable: Bool = true, _ body: (inout State) -> Bool) -> Bool {
        let snapshot = state.withLock { state -> (Int, [Entry], [PendingTrust])? in
            load(&state)
            guard body(&state) else { return nil }
            state.generation += 1
            return (state.generation, state.entries, state.pendingTrust)
        }
        guard let (generation, entries, pendingTrust) = snapshot else { return true }
        guard durable else {
            queueWrite(entries, pendingTrust: pendingTrust, generation: generation)
            return true
        }
        if DispatchQueue.getSpecific(key: onQueue) == true {
            return write(entries, pendingTrust: pendingTrust, generation: generation)
        }
        // concurrency-allow: a durable journal write (a prompt on disk before it goes), already off the main
        // thread; the queue serializes it after the coalesced writes, which run no longer than one write each
        return queue.blockingSync { write(entries, pendingTrust: pendingTrust, generation: generation) }
    }

    /// Generation `generation` in the next coalesced write, off the caller's thread.
    private func queueWrite(_ entries: [Entry], pendingTrust: [PendingTrust], generation: Int) {
        writer.save(to: url, then: { [self] in self.written.withLock { $0 = max($0, generation) } }) { [self] in
            guard let data = encodeIfNewest(entries, pendingTrust: pendingTrust, generation: generation) else {
                throw Superseded()
            }
            try FileManager.checked.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return data
        }
    }

    /// A coalesced write that has nothing to do: a newer generation is on disk, or an unreadable
    /// journal still in place must not be written over. The file keeps what it has.
    private struct Superseded: Error {}

    /// The bytes for generation `generation`, or nil when a newer one is on disk or the unreadable
    /// journal could not be set aside yet. On the queue only.
    private func encodeIfNewest(_ entries: [Entry], pendingTrust: [PendingTrust], generation: Int) -> Data? {
        guard written.withLock({ generation > $0 }), !unreadableBlocks() else { return nil }
        do {
            return try Self.encoder.encode(Document(entries: entries, pendingTrust: pendingTrust))
        } catch {
            Self.logger.error("agent pane prompt journal encode failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// True while an unreadable journal is still in place (setAsideUnreadableFile); tries the move again first.
    private func unreadableBlocks() -> Bool {
        unreadableKept.withLock { kept in
            if kept { kept = !moveUnreadableFileAside() }
            return kept
        }
    }

    /// Reads the file once; an unreadable one is set aside (kept beside it) and the journal starts empty.
    private func load(_ state: inout State) {
        guard !state.loaded else { return }
        state.loaded = true
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url) else {
            setAsideUnreadableFile()
            return
        }
        guard let document = try? Self.decoder.decode(Document.self, from: data) else {
            setAsideUnreadableFile()
            Self.logger.error("agent pane prompt journal unreadable; set aside, starting empty")
            return
        }
        state.entries = document.entries
        state.pendingTrust = document.pendingTrust
    }

    /// Preserve an existing journal when its bytes cannot be read or decoded; a later write must
    /// never overwrite the only copy of prompts waiting for acknowledgement. A move that fails leaves
    /// `unreadableKept` set: every write tries the move again first, and writes nothing until it works.
    private func setAsideUnreadableFile() {
        unreadableKept.withLock { kept in kept = !moveUnreadableFileAside() }
    }

    /// Moves the file beside itself; true when it is gone from `url` (moved, or no longer there).
    private func moveUnreadableFileAside() -> Bool {
        let files = FileManager.checked
        guard files.fileExists(atPath: url.path) else { return true }
        let aside = url.deletingPathExtension()
            .appendingPathExtension("unreadable-\(Int(now().timeIntervalSince1970))")
            .appendingPathExtension(url.pathExtension)
        do {
            try files.moveItem(at: url, to: aside)
            return true
        } catch {
            Self.logger.error("agent pane prompt journal unreadable and not set aside; not overwritten: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// On the queue only (change(durable:_:)).
    @discardableResult
    private func write(_ entries: [Entry], pendingTrust: [PendingTrust], generation: Int) -> Bool {
        written.withLock { last in
            guard generation > last else { return true }
            guard writeFile(entries, pendingTrust: pendingTrust) else { return false }
            last = generation
            return true
        }
    }

    /// Writes the file as `entries` and `pendingTrust`; false when it could not. On the queue only.
    private func writeFile(_ entries: [Entry], pendingTrust: [PendingTrust]) -> Bool {
        // An unreadable journal still in place is never written over (setAsideUnreadableFile).
        if unreadableBlocks() { return false }
        do {
            let data = try Self.encoder.encode(Document(entries: entries, pendingTrust: pendingTrust))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            Self.logger.error("agent pane prompt journal write failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
