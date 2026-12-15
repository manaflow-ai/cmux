public import CmuxNextSettings
import CmuxNextCompat

/// Recent `action.run` and `action.batch` results by idempotency key (plans/cmux-next/state-ownership.md 4.4).
///
/// A retry with the key of a finished run gets that run's reply; a retry
/// while the run is still settling waits for it. A run that never started
/// (`not_run`) leaves no entry, so its retry runs. A key reused for a
/// different request is a conflict. Bounded: the oldest finished entries go
/// first; in-flight entries stay until their run settles.
public final class ControlIdempotencyCache: Sendable {
    public typealias Outcome = Result<JSONValue, ControlError>

    /// What a new run with a key should do.
    enum Claim {
        /// Run it; call ``finish(_:with:)`` or ``forget(_:)`` afterwards.
        case run
        /// It already finished with this outcome.
        case finished(Outcome)
        /// The same run is in flight: await its outcome (nil: it never ran).
        case join(Joiner)
        /// The key was used for a different request.
        case conflict
    }

    struct Joiner: Sendable {
        let cache: ControlIdempotencyCache
        let key: String

        func outcome() async -> Outcome? {
            await withCheckedContinuation { continuation in
                cache.addWaiter(continuation, key: key)
            }
        }
    }

    /// What a key was first used for: a retry must send the same thing.
    enum Fingerprint: Hashable, Sendable {
        /// One `action.run` request.
        case run(ControlActionRequest)
        /// One `action.batch` request: its ops in order.
        case batch([ControlActionRequest])
        /// A browser-page tab request before topology determines its action target.
        case page(method: String, params: [String: JSONValue], callerApp: String?)
    }

    private struct Entry {
        let sequence: UInt64
        var fingerprint: Fingerprint
        var outcome: Outcome?
        var waiters: [CheckedContinuation<Outcome?, Never>] = []
    }

    /// Binary min-heap ordered by insertion `sequence` so eviction pops the
    /// oldest finished entry in O(log L) instead of scanning and shifting an Array.
    private struct FinishedMinHeap {
        struct Item {
            let sequence: UInt64
            let key: String
        }

        private(set) var items: [Item] = []

        var count: Int { items.count }

        mutating func push(_ item: Item) {
            items.append(item)
            var child = items.count - 1
            while child > 0 {
                let parent = (child - 1) >> 1
                if items[parent].sequence <= items[child].sequence { break }
                items.swapAt(parent, child)
                child = parent
            }
        }

        mutating func popMin() -> Item? {
            guard !items.isEmpty else { return nil }
            if items.count == 1 { return items.removeLast() }
            let minimum = items[0]
            items[0] = items.removeLast()
            var parent = 0
            let total = items.count
            while true {
                let left = (parent << 1) + 1
                if left >= total { break }
                let right = left + 1
                let smallest = (right < total && items[right].sequence < items[left].sequence) ? right : left
                if items[parent].sequence <= items[smallest].sequence { break }
                items.swapAt(parent, smallest)
                parent = smallest
            }
            return minimum
        }

        mutating func compact(keeping isLive: (Item) -> Bool) {
            items.removeAll { !isLive($0) }
            guard items.count > 1 else { return }
            for start in stride(from: (items.count >> 1) - 1, through: 0, by: -1) {
                var parent = start
                let total = items.count
                while true {
                    let left = (parent << 1) + 1
                    if left >= total { break }
                    let right = left + 1
                    let smallest = (right < total && items[right].sequence < items[left].sequence) ? right : left
                    if items[parent].sequence <= items[smallest].sequence { break }
                    items.swapAt(parent, smallest)
                    parent = smallest
                }
            }
        }
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var nextSequence: UInt64 = 0
        var finishedHeap = FinishedMinHeap()
    }

    public let limit: Int
    private let state = Mutex(State())

    public init(limit: Int = 256) {
        self.limit = limit
    }

    func claim(_ key: String, fingerprint: Fingerprint) -> Claim {
        state.withLock { state in
            if let entry = state.entries[key] {
                guard entry.fingerprint == fingerprint else { return .conflict }
                if let outcome = entry.outcome { return .finished(outcome) }
                return .join(Joiner(cache: self, key: key))
            }
            let sequence = state.nextSequence
            state.nextSequence &+= 1
            state.entries.updateValue(Entry(sequence: sequence, fingerprint: fingerprint), forKey: key)
            // Oldest finished entry first. An in-flight entry stays until its
            // run calls `finish` or `forget`: those carry only the key, so a
            // recycled key would hand one run's outcome to another.
            while state.entries.count > limit {
                guard let oldest = state.finishedHeap.popMin() else { break }
                if let entry = state.entries[oldest.key],
                   entry.sequence == oldest.sequence,
                   entry.outcome != nil {
                    state.entries.removeValue(forKey: oldest.key)
                }
            }
            return .run
        }
    }

    /// Looks up an existing run without creating an entry on a cache miss.
    /// Join-only reconciliation uses this so an evicted key cannot start a
    /// second mutation.
    func peek(_ key: String, fingerprint: Fingerprint) -> Claim? {
        state.withLock { state in
            guard let entry = state.entries[key] else { return nil }
            guard entry.fingerprint == fingerprint else { return .conflict }
            if let outcome = entry.outcome { return .finished(outcome) }
            return .join(Joiner(cache: self, key: key))
        }
    }

    /// Stores the outcome of a run that started and wakes its joiners.
    func finish(_ key: String, with outcome: Outcome) {
        let waiters = state.withLock { state -> [CheckedContinuation<Outcome?, Never>] in
            guard var entry = state.entries[key], entry.outcome == nil else { return [] }
            entry.outcome = outcome
            let waiters = entry.waiters
            entry.waiters = []
            state.entries.updateValue(entry, forKey: key)
            state.finishedHeap.push(FinishedMinHeap.Item(sequence: entry.sequence, key: key))
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: outcome) }
    }

    /// Drops the entry of a run that never started, so a retry runs.
    func forget(_ key: String) {
        let waiters = state.withLock { state -> [CheckedContinuation<Outcome?, Never>] in
            let removed = state.entries.removeValue(forKey: key)
            if removed?.outcome != nil,
               state.finishedHeap.count > max(state.entries.count * 2, 1024) {
                state.finishedHeap.compact { item in
                    guard let entry = state.entries[item.key] else { return false }
                    return entry.sequence == item.sequence && entry.outcome != nil
                }
            }
            return removed?.waiters ?? []
        }
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    fileprivate func addWaiter(_ waiter: CheckedContinuation<Outcome?, Never>, key: String) {
        let ready = state.withLock { state -> Outcome?? in
            guard var entry = state.entries[key] else { return .some(nil) }
            if let outcome = entry.outcome { return .some(outcome) }
            entry.waiters.append(waiter)
            state.entries.updateValue(entry, forKey: key)
            return .none
        }
        if case .some(let outcome) = ready { waiter.resume(returning: outcome) }
    }

    var count: Int { state.withLock { $0.entries.count } }

    /// Whether the run under `key` recorded its outcome (a retry then replays it at once).
    func hasOutcome(_ key: String) -> Bool { state.withLock { $0.entries[key]?.outcome != nil } }
}
