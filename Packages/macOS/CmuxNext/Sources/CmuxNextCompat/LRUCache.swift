/// A bounded least-recently-used map. `value(for:)` and `set` mark an entry
/// used in O(1); inserting past `capacity` drops the least recently used one.
public nonisolated struct LRUCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var prev: Key?
        var next: Key?
    }

    public let capacity: Int
    private var entries: [Key: Entry] = [:]
    /// Least recently used key.
    private var head: Key?
    /// Most recently used key.
    private var tail: Key?

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    public mutating func value(for key: Key) -> Value? {
        guard let entry = entries[key] else { return nil }
        moveToTail(key)
        return entry.value
    }

    /// Reads without marking the entry used.
    public func peek(_ key: Key) -> Value? { entries[key]?.value }

    public mutating func set(_ value: Value, for key: Key) {
        if var existing = entries[key] {
            existing.value = value
            entries[key] = existing
            moveToTail(key)
            return
        }
        appendTail(key, value: value)
        if entries.count > capacity, let oldest = head {
            _ = removeValue(forKey: oldest)
        }
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = entries.removeValue(forKey: key) else { return nil }
        unlink(removed)
        return removed.value
    }

    public mutating func removeAll(where shouldRemove: (Key) -> Bool) {
        var cursor = head
        while let key = cursor {
            let next = entries[key]?.next
            if shouldRemove(key) {
                _ = removeValue(forKey: key)
            }
            cursor = next
        }
    }

    private mutating func moveToTail(_ key: Key) {
        guard tail != key, let entry = entries[key] else { return }
        unlink(entry)
        appendTail(key, value: entry.value)
    }

    private mutating func unlink(_ entry: Entry) {
        if let prev = entry.prev {
            entries[prev]?.next = entry.next
        } else {
            head = entry.next
        }
        if let next = entry.next {
            entries[next]?.prev = entry.prev
        } else {
            tail = entry.prev
        }
    }

    private mutating func appendTail(_ key: Key, value: Value) {
        let oldTail = tail
        entries[key] = Entry(value: value, prev: oldTail, next: nil)
        if let oldTail {
            entries[oldTail]?.next = key
        } else {
            head = key
        }
        tail = key
    }
}
