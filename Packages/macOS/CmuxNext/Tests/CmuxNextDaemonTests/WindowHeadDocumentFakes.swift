import CmuxNextDaemon
import Foundation

/// The daemon's `personal` projections of the windows, as `put-frontend-projection` keeps them: a put
/// at another revision than the stored one is a "revision conflict", a document over the limit is
/// refused, and a put of the body it holds writes nothing and keeps the revision
/// (`workspace_registry.rs`, "The same body ... is no change").
actor FakeWindowProjections: WindowProjectionStorage {
    private var stored: [String: StoredWindowProjection] = [:]
    /// Each put the daemon wrote: its subject and the bytes of its document.
    private(set) var puts: [(subject: String, bytes: Int)] = []
    /// The most bytes one document may hold (the daemon's limit is 1 MiB).
    private var limit = 1 << 20
    /// The subject whose puts are lost with the connection: the app stopped before that write.
    private var lost: String?
    /// The subject whose puts are stored and not answered: the connection closed after the write.
    private var unanswered: String?
    /// The subject whose puts the daemon refuses for their size, whatever they hold.
    private var refused: String?
    /// The subject whose puts wait on their way until ``release()``.
    private var held: String?
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    static func bytes(_ value: JSONValue) -> Int { (try? JSONEncoder().encode(value).count) ?? 0 }

    func windowProjection(subject: String, timeout: Duration?) async throws -> StoredWindowProjection {
        stored[subject] ?? StoredWindowProjection(revision: 0, schemaVersion: 0, value: .null)
    }

    func putWindowProjection(subject: String, schemaVersion: UInt32, value: JSONValue, expectedRevision: UInt64) async throws -> UInt64 {
        if subject == held {
            await withCheckedContinuation { continuation in
                parked.append(continuation)
                let waiting = arrivals
                arrivals = []
                for arrival in waiting { arrival.resume() }
            }
        }
        if subject == lost { throw DaemonError.connectionClosed(reason: "the app stopped") }
        let revision = stored[subject]?.revision ?? 0
        guard revision == expectedRevision else {
            throw DaemonError.command(cmd: "put-frontend-projection", message: "revision conflict: expected \(expectedRevision), stored \(revision)", code: nil)
        }
        let bytes = Self.bytes(value)
        guard bytes <= limit, subject != refused else {
            throw DaemonError.command(cmd: "put-frontend-projection", message: "frontend projection \(subject) is \(bytes) bytes, over \(limit)", code: nil)
        }
        if let current = stored[subject], current.schemaVersion == schemaVersion, current.value == value { return revision }
        stored[subject] = StoredWindowProjection(revision: revision + 1, schemaVersion: schemaVersion, value: value)
        puts.append((subject, bytes))
        if subject == unanswered { throw DaemonError.connectionClosed(reason: "closed before the answer") }
        return revision + 1
    }

    func revision(_ subject: String) -> UInt64 { stored[subject]?.revision ?? 0 }
    func value(_ subject: String) -> JSONValue { stored[subject]?.value ?? .null }
    func forgetPuts() { puts = [] }
    func setLimit(_ bytes: Int) { limit = bytes }
    func losePuts(of subject: String?) { lost = subject }
    func loseAnswers(of subject: String?) { unanswered = subject }
    func refusePuts(of subject: String?) { refused = subject }
    func hold(_ subject: String) { held = subject }

    /// Returns once a put of the held subject is on its way.
    func heldPutArrived() async {
        guard parked.isEmpty else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func release() {
        held = nil
        let waiting = parked
        parked = []
        for continuation in waiting { continuation.resume() }
    }
}

/// One app run against the fakes: its store, and the mirror that writes its windows' lists.
/// `everyList`: the daemon keeps every list of a window in its record (`window-record-patch-v2`) and
/// the build writes them there; without it the run is a build or a daemon from before that. A test
/// drives one run from one task at a time.
final class WindowRun: @unchecked Sendable {
    let store: WindowStateStore
    private let mirror = WindowRecordMirror()
    private let records: FakeWindowRecords
    private let projections: FakeWindowProjections
    private let everyList: Bool
    /// The build writes a record as patches; without them it puts the record whole (a build from
    /// before `window-record-patch-v1`).
    private let patches: Bool
    /// The window ids the stored head document named each time the lists were about to be written.
    private(set) var headBeforeLists: [[String]] = []
    /// The reads of the records the store made (`WindowStateStore.ListsReader`).
    private let reads: Counter

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        /// A failure each read of the records throws.
        private var failure: (any Error)?
        func add() throws { try lock.withLock { count += 1; if let failure { throw failure } } }
        func fail(_ error: (any Error)?) { lock.withLock { failure = error } }
        var value: Int { lock.withLock { count } }
    }

    /// `now`: the clock the store reads to write the whole document again after five minutes.
    init(projections: FakeWindowProjections, records: FakeWindowRecords, everyList: Bool = true, patches: Bool = true,
         reads: Counter = Counter(), now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.projections = projections
        self.records = records
        self.everyList = everyList
        self.patches = patches
        self.reads = reads
        store = WindowStateStore(storage: projections, readLists: { [records, reads] _ in
            guard everyList else { return nil }
            try reads.add()
            return records.records.mapValues { $0.image }
        }, now: now)
    }

    var listReads: Int { reads.value }

    private func writeLists(_ windows: [WindowRecord]) async -> WindowListsWrite {
        let head = await projections.value("windows-head")
        headBeforeLists.append((head["document"]?["windows"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
        let failure = await mirror.sync(windows, installID: "i", client: records, patches: patches, pagedParts: everyList, log: { _ in })
        return WindowListsWrite(failure: failure, install: mirror.storesEveryList ? "i" : nil)
    }

    /// What `WindowRecordSaver.saveNow` does with the app's windows: the whole document first at
    /// quit and for a change of one window that takes several patches.
    @discardableResult
    func save(_ windows: [WindowRecord], quit: Bool = false) async throws -> (any Error)? {
        let whole = quit || mirror.takesSeveralPatches(windows, pagedParts: everyList)
        return try await store.save(whole: whole, writeLists: { await self.writeLists($0) }) { document in
            document.windows = windows
        }
    }
}
