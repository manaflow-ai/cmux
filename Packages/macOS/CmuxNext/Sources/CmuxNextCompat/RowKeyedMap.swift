/// A dictionary a sidebar row reads, whose every write names its key.
///
/// The storage is private and ``write(_:_:)`` is the one place that changes it: it writes the key, compares what
/// was there with what is there now (`differs`), and only then calls `changed` with the key, where the owner says
/// which rows that key concerns (``WorkspaceRowChanges``). So a write costs its own key, never a walk of the map,
/// a write that changes nothing a row reads says nothing, and no caller can write past the report: the owner keeps
/// the map as a `let`, and the whole map cannot be assigned.
///
/// What a row reads decides `differs`: ``init(presence:)`` for a map a row asks only "is there an entry for this
/// key", ``init(values:)`` for one whose value the row shows.
@MainActor
public final class RowKeyedMap<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]
    private let differs: (Value?, Value?) -> Bool
    private let changed: @MainActor (Key, Value?) -> Void
    /// How many keys were written and compared: one a write, whatever the map holds (tests).
    public private(set) var writes = 0

    /// `differs`: whether a row that read the first value shows something else for the second (nil: no entry).
    /// `changed`: the key and its value now, after a write that differs.
    public init(differs: @escaping (Value?, Value?) -> Bool, changed: @escaping @MainActor (Key, Value?) -> Void) {
        (self.differs, self.changed) = (differs, changed)
    }

    /// A map a row reads only for whether a key has an entry: a write that replaces an entry says nothing.
    public convenience init(presence changed: @escaping @MainActor (Key, Value?) -> Void) {
        self.init(differs: { ($0 == nil) != ($1 == nil) }, changed: changed)
    }

    /// A map whose values a row reads: a write of an equal value says nothing.
    public convenience init(values changed: @escaping @MainActor (Key, Value?) -> Void) where Value: Equatable {
        self.init(differs: { $0 != $1 }, changed: changed)
    }

    // A main-actor generic class needs a nonisolated deinit while the package targets macOS 14 (see `ObservedMap`).
    nonisolated deinit {}

    public subscript(key: Key) -> Value? {
        get { storage[key] }
        set { write(key, newValue) }
    }

    @discardableResult
    public func removeValue(forKey key: Key) -> Value? { write(key, nil) }

    /// The one write: `key` gets `value` (nil: its entry goes). Returns what it had.
    @discardableResult
    private func write(_ key: Key, _ value: Value?) -> Value? {
        writes += 1
        let old = if let value { storage.updateValue(value, forKey: key) } else { storage.removeValue(forKey: key) }
        if differs(old, value) { changed(key, value) }
        return old
    }

    /// Every entry, to read (a copy: a write to it reaches nothing).
    public var all: [Key: Value] { storage }
    public var isEmpty: Bool { storage.isEmpty }
    public var count: Int { storage.count }
    public var keys: Dictionary<Key, Value>.Keys { storage.keys }
    public var values: Dictionary<Key, Value>.Values { storage.values }
}

/// A set a row reads (is this key in it), as a map with no values.
extension RowKeyedMap where Value == Void {
    public func contains(_ key: Key) -> Bool { storage[key] != nil }

    /// Returns whether `key` was new.
    @discardableResult
    public func insert(_ key: Key) -> Bool { write(key, ()) == nil }

    /// Returns `key` when it was in the set.
    @discardableResult
    public func remove(_ key: Key) -> Key? { write(key, nil).map { _ in key } }
}
