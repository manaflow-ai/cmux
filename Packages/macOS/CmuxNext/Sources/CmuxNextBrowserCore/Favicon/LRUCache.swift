/// A small least-recently-used map. `value(for:)` and `set` mark an entry
/// used; inserting past `capacity` drops the least recently used one.
/// A read or an update is O(1): each entry carries the tick of its last use, so
/// only an insert past `capacity` walks the entries (to find the oldest). The
/// favicon readers mark entries on every sidebar row's read; a list of keys in
/// use order made each of those a walk of up to `capacity` keys.
public nonisolated struct LRUCache<Key: Hashable, Value> {
    public let capacity: Int
    private var values: [Key: Entry] = [:]
    /// The last tick handed out; a larger tick is a later use.
    private var tick: UInt64 = 0

    nonisolated private struct Entry {
        var value: Value
        var used: UInt64
    }

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { values.count }

    public mutating func value(for key: Key) -> Value? {
        guard let index = values.index(forKey: key) else { return nil }
        tick &+= 1
        values.values[index].used = tick
        return values.values[index].value
    }

    /// Reads without marking the entry used.
    public func peek(_ key: Key) -> Value? { values[key]?.value }

    public mutating func set(_ value: Value, for key: Key) {
        tick &+= 1
        if let index = values.index(forKey: key) {
            values.values[index] = Entry(value: value, used: tick)
            return
        }
        values[key] = Entry(value: value, used: tick)
        if values.count > capacity, let oldest = values.min(by: { $0.value.used < $1.value.used })?.key {
            values.removeValue(forKey: oldest)
        }
    }

    public mutating func removeAll(where shouldRemove: (Key) -> Bool) {
        values = values.filter { !shouldRemove($0.key) }
    }
}
