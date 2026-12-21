import Foundation

/// A least-recently-used cache with a byte cap and a count cap, for what a list keeps per row and can make again:
/// host pictures (avatars, thumbnails), a host's per-row renderings. Reading an entry marks it used; going over
/// either cap evicts the least recently used entries down to 90% of the cap (so a cache at its cap does not evict on
/// every insert), never the ones marked used since `beginPass()` (what the frame being drawn needs).
///
/// Not thread-safe: use it from one thread (the main thread, as the list's views do).
public final class ListLRUCache<Key: Hashable, Value> {
    public struct Limits: Equatable, Sendable {
        /// The most bytes the entries may cost together (their `cost`).
        public var bytes: Int
        /// The most entries.
        public var count: Int

        public init(bytes: Int, count: Int) {
            self.bytes = bytes
            self.count = count
        }
    }

    private struct Slot {
        var value: Value
        var cost: Int
        var stamp: UInt64
    }

    public var limits: Limits { didSet { trim() } }
    /// Called with each entry the cache evicts (not with ones removed by `removeValue` or `removeAll`).
    public var onEvict: ((Key, Value) -> Void)?
    public private(set) var totalCost = 0
    public private(set) var evictions = 0
    public var count: Int { slots.count }

    private var slots: [Key: Slot] = [:]
    private var clock: UInt64 = 0
    /// Entries used at or after this stamp belong to the current pass (none before the first `beginPass()`).
    private var passStart: UInt64 = .max

    public init(limits: Limits) { self.limits = limits }

    /// The value for `key`, marking it used.
    public func value(for key: Key) -> Value? {
        guard var slot = slots[key] else { return nil }
        clock &+= 1
        slot.stamp = clock
        slots[key] = slot
        return slot.value
    }

    /// Whether `key` has a value, without marking it used.
    public func contains(_ key: Key) -> Bool { slots[key] != nil }

    /// Stores `value` at `cost` bytes, marks it used, and evicts down under the limits.
    public func insert(_ value: Value, for key: Key, cost: Int) {
        clock &+= 1
        if let old = slots[key] { totalCost -= old.cost }
        slots[key] = Slot(value: value, cost: max(0, cost), stamp: clock)
        totalCost += max(0, cost)
        trim()
    }

    @discardableResult
    public func removeValue(for key: Key) -> Value? {
        guard let slot = slots.removeValue(forKey: key) else { return nil }
        totalCost -= slot.cost
        return slot.value
    }

    public func removeAll() {
        slots.removeAll()
        totalCost = 0
    }

    /// Starts a pass (a frame): entries used from now on are kept until the next pass starts.
    public func beginPass() { passStart = clock &+ 1 }

    /// Evicts least recently used entries (not used this pass) until under the limits, then to 90% of them.
    public func trim() {
        guard totalCost > limits.bytes || slots.count > limits.count else { return }
        let byteTarget = limits.bytes - limits.bytes / 10
        let countTarget = limits.count - limits.count / 10
        let candidates = slots.filter { $0.value.stamp < passStart }.sorted { $0.value.stamp < $1.value.stamp }
        for (key, slot) in candidates {
            guard totalCost > byteTarget || slots.count > countTarget else { break }
            slots[key] = nil
            totalCost -= slot.cost
            evictions += 1
            onEvict?(key, slot.value)
        }
    }
}
