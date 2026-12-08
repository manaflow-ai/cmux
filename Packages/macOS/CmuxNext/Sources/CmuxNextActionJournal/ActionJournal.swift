import CmuxNextCompat
import Darwin
public import Foundation

private struct UserClosedState: Sendable {
    var workspaceIDs: Set<String> = []
    var workspaceKeys: Set<String> = []
    var tabIDs: Set<String> = []

    mutating func apply(_ record: ActionJournalRecord) {
        guard record.isUser else { return }
        if record.kind == ActionJournalKind.close.rawValue {
            if record.targetKind == "workspace" {
                if let id = record.workspaceID { workspaceIDs.insert(id) }
                if let key = record.workspaceKey { workspaceKeys.insert(key) }
            } else if record.targetKind == "tab" {
                if let tab = record.tabID { tabIDs.insert(tab) }
            }
        } else if record.kind == ActionJournalKind.reopen.rawValue || record.kind == ActionJournalKind.open.rawValue {
            if record.targetKind == "workspace" {
                if let id = record.workspaceID { workspaceIDs.remove(id) }
                if let key = record.workspaceKey { workspaceKeys.remove(key) }
            } else if record.targetKind == "tab" {
                if let tab = record.tabID { tabIDs.remove(tab) }
            }
        }
    }
}

/// Non-blocking, lock-free user and agent action journal for the macOS app.
///
/// - Producers call ``record(_:)`` or ``recordTyping(surfaceID:surfaceKind:workspaceID:tabID:paneID:windowID:isSecureInput:)``
///   from the main thread (or any thread) with zero file I/O, zero UTC string formatting,
///   and zero mutex contention on the ring buffer.
/// - Flushing happens strictly off-main on a demand-driven serial `DispatchQueue` woken only when
///   new records enter the ring, coalescing normal bursts (250 ms one-shot) while flushing user
///   closes immediately (zero periodic timers, zero idle wakeups).
/// - Startup hydration is deferred via ``startHydration()`` (called after the first window frame)
///   and loads the tiny `user-closed.json` snapshot (< 4 KiB) instead of scanning JSONL logs.
/// - Privacy rule: typing events record only surface identity + timestamp, never typed text, and are
///   suppressed completely whenever secure input / password entry is active.
public final class ActionJournal: Sendable {
    private static let coalesceFlushMs = 250

    public let isEnabled: Bool
    public let store: ActionJournalStore?
    private let ring: LockFreeActionRing<ActionJournalRecord>
    private let flushScheduled = Atomic<Bool>(false)
    private let hydrated = Atomic<Bool>(false)
    private let nextSeq = Atomic<UInt64>(1)
    private let lastTypingNs = Atomic<UInt64>(0)
    private let lastTypingSurfaceHash = Atomic<UInt64>(0)
    private let flushQueue = DispatchQueue(label: "com.cmux.action-journal.flush", qos: .utility)
    private let closedState = Mutex<UserClosedState>(UserClosedState())
    private let inMemory = Mutex<[ActionJournalRecord]>([])
    private let typingCoalesceNs: UInt64

    /// Opens an action journal writing to `<directory>/app-actions.jsonl` (or in-memory if `directory == nil`).
    /// Does zero disk I/O during `init` so launch TTI is unaffected; call ``startHydration()`` after first frame.
    public init(
        directory: URL?,
        rotation: ActionJournalRotation = ActionJournalRotation(),
        ringCapacity: Int = 4096,
        typingCoalesceInterval: TimeInterval = 1.0,
        enabled: Bool? = nil
    ) {
        if let enabled {
            self.isEnabled = enabled
        } else {
            let env = ProcessInfo.processInfo.environment["CMUX_ACTION_JOURNAL"]?.lowercased()
            self.isEnabled = !(env == "0" || env == "false" || env == "off")
        }
        self.store = directory.map { ActionJournalStore(directory: $0, rotation: rotation) }
        self.ring = LockFreeActionRing(capacity: ringCapacity)
        self.typingCoalesceNs = UInt64(max(0, typingCoalesceInterval) * 1_000_000_000)
    }

    /// Hydrates the user-closed set and sequence counter off-main after launch settles.
    /// Reads only the compact `user-closed.json` snapshot (< 4 KiB) when present.
    public func startHydration() {
        guard isEnabled, let store else { return }
        let (exchanged, _) = hydrated.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiringAndReleasing
        )
        guard exchanged else { return }
        flushQueue.async { [weak self] in
            self?.hydrateOnFlushQueue(store: store)
        }
    }

    private func hydrateOnFlushQueue(store: ActionJournalStore) {
        var maxSeq: UInt64 = 0
        if let snap = store.readUserClosedSnapshot() {
            maxSeq = snap.maxSeq
            closedState.withLock { state in
                state.workspaceIDs.formUnion(snap.workspaceIDs)
                state.workspaceKeys.formUnion(snap.workspaceKeys)
                state.tabIDs.formUnion(snap.tabIDs)
            }
        } else {
            let existing = store.readAll()
            closedState.withLock { state in
                for record in existing {
                    state.apply(record)
                    if record.seq > maxSeq { maxSeq = record.seq }
                }
            }
        }
        if maxSeq > 0 {
            var current = nextSeq.load(ordering: .relaxed)
            // wakeup-allow: bounded CAS loop to advance sequence above hydrated max
            while current <= maxSeq {
                let (ok, observed) = nextSeq.weakCompareExchange(
                    expected: current,
                    desired: maxSeq &+ 1,
                    ordering: .relaxed
                )
                if ok { break }
                current = observed
            }
        }
    }

    /// Lock-free, non-blocking enqueue. Safe to call on the main thread; never performs I/O
    /// and defers ISO-8601 string formatting to the background flush queue.
    @discardableResult
    public func record(_ input: ActionJournalRecord) -> Bool {
        guard isEnabled else { return false }
        var record = input.sanitized()
        if record.seq == 0 {
            record.seq = nextSeq.wrappingAdd(1, ordering: .relaxed).oldValue
        }
        if record.atMs == 0 {
            record.atMs = Self.nowUnixMs()
        }
        if record.source == nil {
            record.source = "app"
        }
        let affectsClosedState = record.isUser && (record.kind == ActionJournalKind.close.rawValue
            || record.kind == ActionJournalKind.reopen.rawValue
            || record.kind == ActionJournalKind.open.rawValue)
        if affectsClosedState {
            closedState.withLock { $0.apply(record) }
        }
        if store == nil {
            if record.at.isEmpty {
                record.at = formatActionJournalUTC(record.atMs)
            }
            inMemory.withLock { list in
                if list.count >= 2048 {
                    list.removeFirst(list.count - 2047)
                }
                list.append(record)
            }
            return true
        }
        let accepted = ring.push(record)
        if accepted {
            scheduleFlushIfNeeded(immediate: affectsClosedState)
        }
        return accepted
    }

    /// Privacy-safe typing recorder: records ONLY which surface the user typed in and when.
    /// Never accepts typed text, and drops immediately when `isSecureInput` is true.
    /// Coalesces rapid keystroke bursts per surface on the hot path using two atomics.
    @discardableResult
    public func recordTyping(
        surfaceID: String?,
        surfaceKind: String,
        workspaceID: String? = nil,
        workspaceKey: String? = nil,
        tabID: String? = nil,
        paneID: String? = nil,
        windowID: String? = nil,
        isSecureInput: Bool
    ) -> Bool {
        if !isEnabled || isSecureInput { return false }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let surfaceHash = Self.fnv1a64(surfaceID ?? tabID ?? paneID ?? surfaceKind)
        let prevNs = lastTypingNs.load(ordering: .relaxed)
        let prevHash = lastTypingSurfaceHash.load(ordering: .relaxed)
        if prevHash == surfaceHash && nowNs >= prevNs && (nowNs - prevNs) < typingCoalesceNs {
            return false
        }
        lastTypingNs.store(nowNs, ordering: .relaxed)
        lastTypingSurfaceHash.store(surfaceHash, ordering: .relaxed)
        return record(ActionJournalRecord(
            kind: .typing,
            targetKind: "surface",
            actionID: "surface.typing",
            actor: "user",
            actorKind: .user,
            source: "app",
            entrypoint: "key",
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            surfaceID: surfaceID,
            surfaceKind: surfaceKind,
            title: nil,
            detail: nil
        ))
    }

    public func wasWorkspaceClosedByUser(workspaceID: String? = nil, workspaceKey: String? = nil) -> Bool {
        closedState.withLock { state in
            if let workspaceID, state.workspaceIDs.contains(workspaceID) { return true }
            if let workspaceKey, state.workspaceKeys.contains(workspaceKey) { return true }
            return false
        }
    }

    public func wasTabClosedByUser(tabID: String) -> Bool {
        closedState.withLock { $0.tabIDs.contains(tabID) }
    }

    public var droppedCount: UInt64 {
        ring.droppedCount
    }

    /// Flushes all pending ring entries off-main and returns filtered entries (oldest first).
    public func flushAndQuery(_ query: ActionJournalQuery) async -> ActionJournalReport {
        await withCheckedContinuation { continuation in
            flushQueue.async { [self] in
                self.drainToDisk()
                let report = self.buildReport(query: query)
                continuation.resume(returning: report)
            }
        }
    }

    /// Synchronously drains pending entries to disk (used on app termination and in unit tests).
    public func flushSync() {
        flushQueue.sync {
            self.drainToDisk()
        }
    }

    private func scheduleFlushIfNeeded(immediate: Bool) {
        let (exchanged, _) = flushScheduled.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiringAndReleasing
        )
        guard exchanged else {
            if immediate {
                flushQueue.async { [weak self] in
                    self?.drainToDisk()
                }
            }
            return
        }
        if immediate {
            flushQueue.async { [weak self] in
                self?.drainLoop()
            }
        } else {
            // Demand-driven one-shot coalesce: 50 rapid actions -> 1 wakeup + 1 write; 0 wakeups when idle.
            flushQueue.asyncAfter(deadline: .now() + .milliseconds(Self.coalesceFlushMs)) { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        // wakeup-allow: bounded two-pass lock-free drain to avoid stranded writes
        while true {
            flushScheduled.store(false, ordering: .releasing)
            drainToDisk()
            if !ring.hasPending {
                return
            }
            let (exchanged, _) = flushScheduled.compareExchange(
                expected: false,
                desired: true,
                ordering: .acquiringAndReleasing
            )
            if !exchanged {
                return
            }
        }
    }

    private func drainToDisk() {
        guard let store else { return }
        var batch: [ActionJournalRecord] = []
        batch.reserveCapacity(64)
        var closedDirty = false
        var maxSeq: UInt64 = 0
        // wakeup-allow: drains currently published slots then exits immediately
        while true {
            batch.removeAll(keepingCapacity: true)
            let count = ring.drain(into: &batch)
            if count == 0 { break }
            for rec in batch {
                if rec.seq > maxSeq { maxSeq = rec.seq }
                if rec.isUser && (rec.kind == ActionJournalKind.close.rawValue
                    || rec.kind == ActionJournalKind.reopen.rawValue
                    || rec.kind == ActionJournalKind.open.rawValue)
                {
                    closedDirty = true
                }
            }
            try? store.appendBatch(batch)
        }
        if closedDirty {
            let snap = closedState.withLock { state in
                UserClosedSnapshot(
                    maxSeq: maxSeq,
                    workspaceIDs: Array(state.workspaceIDs),
                    workspaceKeys: Array(state.workspaceKeys),
                    tabIDs: Array(state.tabIDs)
                )
            }
            store.writeUserClosedSnapshot(snap)
        }
    }

    private func buildReport(query: ActionJournalQuery) -> ActionJournalReport {
        if let store {
            let (entries, scanned) = store.queryNewestFirst(query)
            return ActionJournalReport(
                dir: store.directory.path,
                diskBytes: store.diskBytes(),
                dropped: ring.droppedCount,
                total: scanned,
                entries: entries
            )
        } else {
            let all = inMemory.withLock { $0 }
            var filtered = all.filter { query.matches($0) }
            if filtered.count > query.limit {
                filtered.removeFirst(filtered.count - query.limit)
            }
            return ActionJournalReport(
                dir: nil,
                diskBytes: 0,
                dropped: ring.droppedCount,
                total: all.count,
                entries: filtered
            )
        }
    }

    private static func nowUnixMs() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        let sec = UInt64(max(0, ts.tv_sec))
        let ms = UInt64(max(0, ts.tv_nsec)) / 1_000_000
        return sec &* 1000 &+ ms
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
