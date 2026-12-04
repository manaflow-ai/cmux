public import Observation

/// A dictionary whose entries are observed one key at a time
/// (perf-speed-of-light.md I2: a read of a collection is a read of every
/// element). Reading `map[key]` observes that key only, so a write of
/// another key re-runs nothing that read this one; a write of an equal
/// value notifies nobody. A reader that needs every entry (`keys`,
/// `entries`) observes `keysRevision` and the entries it reads.
///
/// The map itself is not `@Observable`: each key has one ``ObservedMapCell``,
/// a class that is not generic, and a read observes that cell. An `@Observable`
/// class that is generic (by its own parameters or as a type nested in one)
/// makes a key path at run time on every access (`swift_getKeyPath`), and this
/// map is read per sidebar row and per tab title: 10% of a busy main thread at
/// 1,200 workspaces. A cell's key path is a static object.
///
/// The slot of a key is made on its first read or write (an unobserved
/// write), so a reader that looks before the key has a value still hears
/// the first one. A removal wakes the key's readers and then drops its slot:
/// a woken reader reads again, and that read makes a new slot, so it hears the
/// key come back. Slots of keys read while they had no value stay until
/// `compact()` (their readers wait on them). A `sparse` map makes no slot on a
/// read (see `init(sparse:)`).
@MainActor
public final class ObservedMap<Key: Hashable & Sendable, Value: Equatable> {
    /// One key's value and the cell its readers observe.
    private struct Slot {
        var value: Value?
        let cell: ObservedMapCell
    }

    private var slots: [Key: Slot] = [:]
    /// The keys with a value, unobserved (`keys` observes `keysCell` instead).
    private var present: Set<Key> = []
    /// Moves when a key gets its first value or loses it.
    private let keysCell = ObservedMapCell()

    /// Bumped when a key gets its first value or loses it.
    public var keysRevision: UInt64 { keysCell.revision }

    /// A sparse map (few keys of many read ones ever have a value): a read of a key with no slot
    /// observes `keysRevision` and makes no slot, so readers of thousands of absent keys (every tab's
    /// title asking for a subagent name) cost one observation entry, not one slot and entry each;
    /// they all re-run when some key gets its first value or loses it.
    /// Leo's NIGHTLY a4a8e83, 2026-11-30: 152 ms in `_AccessList.addAccess` from `SubagentTabTitles.title(ofTab:)`.
    private let sparse: Bool

    public init(sparse: Bool = false) { self.sparse = sparse }

    // A main-actor generic class needs a nonisolated deinit while the package targets macOS 14: the
    // implicit isolated deinit crashes swift-frontend 6.3.3's Release inliner (EarlyPerfInliner,
    // isCallerAndCalleeLayoutConstraintsCompatible) on its deallocating deinit. This one touches nothing.
    nonisolated deinit {}

    /// The value of `key` for a reader, observing its cell; for a key with no slot, a new slot's cell (so the reader
    /// hears its first value), or for a sparse map nil observing the key set.
    private func read(_ key: Key) -> Value? {
        if let slot = slots[key] {
            _ = slot.cell.revision
            return slot.value
        }
        if sparse {
            _ = keysCell.revision
            return nil
        }
        let cell = ObservedMapCell()
        slots[key] = Slot(value: nil, cell: cell)
        _ = cell.revision
        return nil
    }

    /// How many keys have a slot (tests).
    var slotCount: Int { slots.count }

    /// The value of `key`; observes `key` only.
    public subscript(key: Key) -> Value? {
        get { read(key) }
        set {
            if let newValue { store(newValue, for: key) } else { remove(key) }
        }
    }

    /// Writes `value` for `key`. The order is the one the map had as an `@Observable` class: the slot exists, then
    /// the key set's will-set (with `present` not yet changed), then the key's cell's (with the old value still stored).
    private func store(_ value: Value, for key: Key) {
        let slot: Slot
        if let held = slots[key] {
            slot = held
        } else {
            slot = Slot(value: nil, cell: ObservedMapCell())
            slots[key] = slot
        }
        guard slot.value != value else { return }
        if slot.value == nil {
            keysCell.revision &+= 1
            present.insert(key)
        }
        slot.cell.revision &+= 1
        slots[key]?.value = value
    }

    /// Removes the value of `key`: wakes its readers, then drops its slot. A removal of a key with no value makes and
    /// changes nothing (a slot of a key read while absent stays for its readers).
    private func remove(_ key: Key) {
        guard let slot = slots[key], slot.value != nil else { return }
        keysCell.revision &+= 1
        present.remove(key)
        slot.cell.revision &+= 1
        slots[key] = nil
    }

    /// The value of `key` (the subscript as a call); observes `key` only.
    public func value(of key: Key) -> Value? { read(key) }

    /// The value of `key`, or `fallback` when it has none; observes `key` only.
    public subscript(key: Key, default fallback: @autoclosure () -> Value) -> Value {
        get { read(key) ?? fallback() }
        set { self[key] = newValue }
    }

    /// The keys with a value (observes the key set, not the values).
    public var keys: [Key] {
        _ = keysCell.revision
        return Array(present)
    }

    /// Every key with its value (observes the key set and every value).
    public var entries: [(key: Key, value: Value)] {
        _ = keysCell.revision
        return slots.compactMap { key, slot in
            guard let value = slot.value else { return nil }
            _ = slot.cell.revision
            return (key: key, value: value)
        }
    }

    /// Removes and returns the value of `key`.
    @discardableResult
    public func removeValue(forKey key: Key) -> Value? {
        let old = slots[key]?.value
        self[key] = nil
        return old
    }

    /// Removes the slot for a key that is gone for good. A reader of the slot
    /// is invalidated once before the slot itself is released.
    func removeSlot(forKey key: Key) {
        guard let slot = slots.removeValue(forKey: key) else { return }
        if slot.value != nil {
            keysCell.revision &+= 1
            present.remove(key)
            slot.cell.revision &+= 1
        }
    }

    /// Drops the slots of keys without a value that nobody can be waiting on
    /// for `keep` false (a pane or tab that is gone).
    public func compact(keeping keep: (Key) -> Bool) {
        for (key, slot) in slots where !keep(key) {
            if slot.value != nil {
                keysCell.revision &+= 1
                present.remove(key)
                slot.cell.revision &+= 1
            }
            slots[key] = nil
        }
    }
}

/// Kept from when the map was an `@Observable` class, so its public conformance does not change. The map's readers
/// observe its cells; the map has no registrar of its own.
extension ObservedMap: Observable {}

/// What the readers of one ``ObservedMap`` key (or of its key set) observe: moves on each change. Not generic and not
/// nested in a generic type, so the key path of `revision` is one static object, not one made per access.
@MainActor @Observable
final class ObservedMapCell {
    var revision: UInt64 = 0
}
