import Observation

/// The provider key of each store page tab (the daemon's tab id: the key the page's view and state live under), with
/// the observable cells its title reads, so that a tracked reader of a page tab's title (a sidebar row, the control
/// snapshot, Search Tabs) wakes when that title changes and on no other tab's change.
///
/// A store page tab's title depends on its key and on what its provider shows under the key. A restored tab has no
/// key until its first show, and shows its route's title or the page's name; the first show gives it a key, and the
/// provider then names what it shows (a diff tab's repository). Later the provider can show another thing under the
/// same key (a diff tab's new patch). ``observedKey(of:owner:)`` reads one cell: the key's when the tab has one, else
/// the tab id's. A key given to a tab id (``subscript(_:)``) wakes the readers of that tab id, a key that a tab id
/// leaves for another key or that its last tab id leaves wakes the readers of that key, and ``titleChanged(_:)``
/// wakes the readers of a key. Each costs O(1). A provisional tab's id that leaves a key the store's tab holds too
/// wakes no one: the store's tab shows the same title.
///
/// The cells go with what they name. A key's cell goes when the last tab id under the key leaves (the tab closed). A
/// tab id's cell goes once its tab record is gone (a sweep when the cells double, O(1) per cell made): a tab can close
/// before it shows, and nothing here hears that close.
@MainActor public final class StoreTabKeys {
    /// A tab record that a tab id's cell does not keep alive.
    private struct Owner {
        weak var object: AnyObject?
    }

    private var keys: [String: String] = [:]
    /// How many tab ids each key is under (a provisional tab and the store's tab share a key while it settles).
    private var holders: [String: Int] = [:]
    private var keyCells: [String: StoreTabTitleCell] = [:]
    private var idCells: [String: (owner: Owner, cell: StoreTabTitleCell)] = [:]
    /// The tab id cells at which the next read that makes one sweeps out those whose tab record is gone.
    private var sweepAt: Int
    private let leastSweep: Int

    public init(leastSweep: Int = 256) {
        self.leastSweep = leastSweep
        sweepAt = leastSweep
    }

    /// The key of tab `id`, read untracked. A set wakes the readers of `id` (it has a key now) and of the key it had
    /// when `id` moves to another key or was its last tab id.
    public subscript(id: String) -> String? {
        get { keys[id] }
        set {
            let old = keys[id]
            guard old != newValue else { return }
            keys[id] = newValue
            if let newValue { holders[newValue, default: 0] += 1 }
            if let old { leave(old, rekeyed: newValue != nil) }
            idCells[id]?.cell.touch()
        }
    }

    /// The keys of all tabs (one per tab id).
    public var values: Dictionary<String, String>.Values { keys.values }

    /// Drops tab `id`'s key and returns it.
    @discardableResult
    public func removeValue(forKey id: String) -> String? {
        let old = keys[id]
        self[id] = nil
        return old
    }

    /// The key of tab `id` (`owner`: its tab record), read so that a tracked caller wakes when the tab gets a key or
    /// leaves it, or when the title under its key changes (``titleChanged(_:)``).
    public func observedKey(of id: String, owner: AnyObject) -> String? {
        if let key = keys[id] {
            let cell = keyCells[key] ?? StoreTabTitleCell()
            keyCells[key] = cell
            _ = cell.revision
            return key
        }
        let cell: StoreTabTitleCell
        if let entry = idCells[id] {
            cell = entry.cell
            if entry.owner.object !== owner { idCells[id]?.owner.object = owner }
        } else {
            cell = StoreTabTitleCell()
            idCells[id] = (Owner(object: owner), cell)
            if idCells.count > sweepAt { sweep() }
        }
        _ = cell.revision
        return nil
    }

    /// The provider shows another thing under `key` (its title changed): wakes the readers of `key`.
    public func titleChanged(_ key: String) {
        keyCells[key]?.touch()
    }

    /// The cells kept now (tests).
    public var cellCount: Int { keyCells.count + idCells.count }

    /// A tab id left `key` (for another key when `rekeyed`): the key's cell goes with its last tab id, and wakes its
    /// readers then or when the tab id took another key.
    private func leave(_ key: String, rekeyed: Bool) {
        let left = (holders[key] ?? 1) - 1
        holders[key] = left > 0 ? left : nil
        let cell = left > 0 ? keyCells[key] : keyCells.removeValue(forKey: key)
        if left == 0 || rekeyed { cell?.touch() }
    }

    /// Drops the tab id cells whose tab record is gone, with no wake: no reader holds that record.
    private func sweep() {
        idCells = idCells.filter { $0.value.owner.object != nil }
        sweepAt = max(leastSweep, 2 * idCells.count)
    }
}

/// The observable counter of one key or tab id (``StoreTabKeys``).
@Observable @MainActor final class StoreTabTitleCell {
    private(set) var revision: UInt64 = 0

    func touch() { revision &+= 1 }
}
