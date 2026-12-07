public import Observation

/// A dictionary whose entries are observed one key at a time
/// (perf-speed-of-light.md I2: a read of a collection is a read of every
/// element). Reading `map[key]` observes that key only, so a write of
/// another key re-runs nothing that read this one; a write of an equal
/// value notifies nobody. A reader that needs every entry (`keys`,
/// `entries`) observes `keysRevision` and the entries it reads.
///
/// One registrar serves every key: a key is observed through its own key path
/// (`\.[observed: key]`), never through an object per key. An object per key made
/// a sidebar row's tracking hold one access-list entry, one registrar and one
/// lock per key it read; the row map then spent its time in the allocator, and
/// with Chromium's allocator as the process's malloc zone, waiting on its lock
/// on a loaded Mac (hang-watch 9d86377841, cmuxterm-hq).
///
/// A reader that looks before the key has a value still hears the first one,
/// and a reader of a removed key hears it come back: observing a key path
/// needs no value for its key. A key's first read makes its key path once (no
/// object, registrar or lock); `removeSlot` and `compact` drop it with the key.
/// A `sparse` map makes not even that on a read of an absent key (see `init(sparse:)`).
@MainActor @Observable
public final class ObservedMap<Key: Hashable & Sendable, Value: Equatable> {
    @ObservationIgnored private var values: [Key: Value] = [:]
    /// Each key's key path, made once: a read then allocates nothing. Dropped with the key (`removeSlot`, `compact`).
    @ObservationIgnored private var paths: [Key: KeyPath<ObservedMap, Value?>] = [:]
    /// Fixed bucket key paths for sparse absent-key tracking: zero per-key allocation while avoiding
    /// waking all 2,800+ absent readers when one unrelated key appears or disappears.
    @ObservationIgnored private var sparseBuckets: [Int: KeyPath<ObservedMap, UInt8>] = [:]
    private static var sparseBucketMask: Int { 255 }
    /// Bumped when a key gets its first value or loses it.
    public private(set) var keysRevision: UInt64 = 0

    /// A sparse map (few keys of many read ones ever have a value): a read of a key with no value and no
    /// key path observes `keysRevision` and makes nothing, so readers of thousands of absent keys (every tab's
    /// title asking for a subagent name) cost one observation entry, not one each; they all re-run when some
    /// key gets its first value or loses it.
    /// Leo's NIGHTLY a4a8e83, 2026-11-30: 152 ms in `_AccessList.addAccess` from `SubagentTabTitles.title(ofTab:)`.
    private let sparse: Bool

    public init(sparse: Bool = false) { self.sparse = sparse }

    // A main-actor generic class needs a nonisolated deinit while the package targets macOS 14: the
    // implicit isolated deinit crashes swift-frontend 6.3.3's Release inliner (EarlyPerfInliner,
    // isCallerAndCalleeLayoutConstraintsCompatible) on its deallocating deinit. This one touches nothing.
    nonisolated deinit {}

    /// The key path a reader of `key` observes and a write of `key` notifies.
    private subscript(observed key: Key) -> Value? { values[key] }
    private subscript(sparseBucket bucket: Int) -> UInt8 { 0 }

    private func sparseBucketPath(for key: Key) -> KeyPath<ObservedMap, UInt8> {
        let bucket = Int(bitPattern: UInt(bitPattern: key.hashValue) & UInt(Self.sparseBucketMask))
        if let path = sparseBuckets[bucket] { return path }
        let path = \ObservedMap.[sparseBucket: bucket]
        sparseBuckets[bucket] = path
        return path
    }

    private func path(_ key: Key) -> KeyPath<ObservedMap, Value?> {
        if let path = paths[key] { return path }
        let path = \ObservedMap.[observed: key]
        paths[key] = path
        return path
    }

    private func read(_ key: Key) -> Value? {
        if sparse, paths[key] == nil, values[key] == nil {
            access(keyPath: sparseBucketPath(for: key))
            return nil
        }
        access(keyPath: path(key))
        return values[key]
    }

    private func write(_ key: Key, _ newValue: Value?) {
        let old = values[key]
        guard old != newValue else { return }
        let presence = (old == nil) != (newValue == nil)
        withMutation(keyPath: path(key)) {
            if let newValue { values[key] = newValue } else { values.removeValue(forKey: key) }
        }
        if presence {
            keysRevision &+= 1
            if sparse { withMutation(keyPath: sparseBucketPath(for: key)) {} }
        }
    }

    /// The value of `key`; observes `key` only.
    public subscript(key: Key) -> Value? {
        get { read(key) }
        set { write(key, newValue) }
    }

    /// The value of `key` (the subscript as a call); observes `key` only.
    public func value(of key: Key) -> Value? { read(key) }

    /// The value of `key`, or `fallback` when it has none; observes `key` only.
    public subscript(key: Key, default fallback: @autoclosure () -> Value) -> Value {
        get { read(key) ?? fallback() }
        set { write(key, newValue) }
    }

    /// The keys with a value (observes the key set, not the values).
    public var keys: [Key] {
        _ = keysRevision
        return Array(values.keys)
    }

    /// Every key with its value (observes the key set and every value).
    public var entries: [(key: Key, value: Value)] {
        _ = keysRevision
        return values.map { key, value in
            access(keyPath: path(key))
            return (key, value)
        }
    }

    /// Removes and returns the value of `key`.
    @discardableResult
    public func removeValue(forKey key: Key) -> Value? {
        let old = values[key]
        write(key, nil)
        return old
    }

    /// The keys stored, unobserved (tests: a read stores nothing).
    var storedKeyCount: Int { values.count }
    /// The keys with a made key path (tests: a sparse read makes none; removal and compaction drop them).
    var slotCount: Int { paths.count }

    /// Removes a key that is gone for good; a reader of it is invalidated once.
    func removeSlot(forKey key: Key) {
        write(key, nil)
        paths.removeValue(forKey: key)
    }

    /// Drops the keys for `keep` false (a pane or tab that is gone); a reader of
    /// one that had a value is invalidated once.
    public func compact(keeping keep: (Key) -> Bool) {
        for key in values.keys where !keep(key) { write(key, nil) }
        for key in paths.keys where !keep(key) { paths.removeValue(forKey: key) }
    }
}
