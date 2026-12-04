import CmuxNextWakeups
import Observation

/// One observable cell per workspace id (the public id `ws_…`, or the key) that a wait reads
/// (main-thread-scheduling.md section 3, O9: "wait on the one id (a per-id cell), not on the list"). A lookup by id that a wait re-runs under observation reads
/// its id's cell (``read(_:)``), and the index touches the cell each time it keys a workspace under that id or drops it
/// (``touch(_:)``). A wait for one id is woken by that id only: never by a change of another workspace, and never by
/// a walk of the list.
///
/// Every read makes its id's cell, tracked or not (a lookup cannot tell), and a touch removes it: the observers of a
/// touched cell are woken, and one that runs again reads a new cell. A cell of an id the store holds goes when that
/// workspace goes (the index touches it). A lookup of an id the store does not hold (a closed workspace, another
/// machine's workspace) would keep its cell for the life of the app, so the map is bounded: when it passes ``bound``,
/// the next main-thread turn walks the cells once (``clear()``). A cell whose id the owner holds (``holds``) stays,
/// and no reader is woken. A cell of an absent id is touched once and dropped: its untracked lookup's cell goes, and a
/// reader that still waits for that id wakes and reads a new cell. So a clear wakes no reader of a workspace the store
/// holds, however many there are. The clear runs in its own turn, never inside a tracked computation: such a
/// computation registers on the cells it read only when it ends, so a cell touched and dropped while it ran would
/// hold its registration and never wake it.
///
/// An id that comes between the read that asks for a clear and the clear: the index touches its cell (its readers
/// wake) and removes it, and a reader that reads again makes a cell the clear keeps (the id is held). An id that goes
/// between them: the index touches and removes its cell likewise; a reader that reads again makes a cell of an absent
/// id, which the clear touches once more (a second wake, never a lost one). A kept cell stays under its id, so the
/// touch of a later change finds it.
///
/// The bound is twice the cells the last clear kept plus the readers of absent ids that read again since then
/// (``readAgain``), at least ``leastBound``. So a walk costs O(1) per read made since the last one, and readers of
/// absent ids that are more than the bound do not ask for a clear on every turn (each clear wakes them, and they read
/// their cells again).
@MainActor final class IDWaitCells<ID: Hashable> {
    private var cells: [ID: IDWaitCell] = [:]
    /// The cells of absent ids the last clear touched: a read of one of them is a reader that read again (counted in
    /// ``readAgain``); it takes the cell back. The next clear drops the rest, which no reader observes (the clear woke
    /// every observer they had, and one that read again took its cell back).
    private var cleared: [ID: IDWaitCell] = [:]
    /// How many cells the map holds before the next main-thread turn walks it.
    private(set) var bound: Int
    /// The least ``bound``.
    let leastBound: Int
    /// The cells the last clear kept (their ids were held).
    private var kept = 0
    /// Reads of a cell the last clear touched, since that clear: the readers that wait for an absent id.
    private var readAgain = 0
    private var clearQueued = false
    /// Whether the owner holds a record under an id now: an untracked peek at its index (the store sets it). A cell
    /// of a held id is kept by a clear, with no wake.
    var holds: (ID) -> Bool = { _ in false }

    init(leastBound: Int = 1_024) {
        self.leastBound = leastBound
        bound = leastBound
    }

    /// A generic main-actor class: its implicit isolated deinit crashes the Release optimizer (Swift 6.3.3).
    nonisolated deinit {}

    /// The cells kept now (tests).
    var count: Int { cells.count + cleared.count }

    /// Reads `id`'s cell: a tracked caller is woken when the index keys or drops a record under `id`.
    func read(_ id: ID) {
        let cell: IDWaitCell
        if let known = cells[id] {
            cell = known
        } else {
            if let back = cleared.removeValue(forKey: id) {
                cell = back
                readAgain += 1
            } else {
                cell = IDWaitCell()
            }
            cells[id] = cell
            if cells.count > bound { clearLater() }
        }
        _ = cell.revision
    }

    /// The index keyed or dropped a record under `id`: wakes the observers of its cell (none read: nothing to do).
    func touch(_ id: ID) {
        guard let cell = cells.removeValue(forKey: id) ?? cleared.removeValue(forKey: id) else { return }
        cell.revision &+= 1
    }

    /// Walks the map on the next main-thread turn (once, however many reads pass the bound before it).
    private func clearLater() {
        guard !clearQueued else { return }
        clearQueued = true
        MainDelivery().later { [weak self] in self?.clear() }
    }

    /// Keeps the cells of held ids, touches every other cell once and drops it. The bound first takes in the readers
    /// that read again since the last clear: when they are what passed it, nothing is dropped. The maps are set before
    /// the first touch: an observer that reads again inside the touch finds its cell in `cleared` and takes it back.
    private func clear() {
        clearQueued = false
        bound = max(bound, 2 * (kept + readAgain))
        guard cells.count > bound else { return }
        var held: [ID: IDWaitCell] = [:], absent: [ID: IDWaitCell] = [:]
        for (id, cell) in cells {
            if holds(id) { held[id] = cell } else { absent[id] = cell }
        }
        kept = held.count
        bound = max(leastBound, 2 * (kept + readAgain))
        readAgain = 0
        (cells, cleared) = (held, absent)
        for cell in absent.values { cell.revision &+= 1 }
    }
}

/// The observable counter of one id (``IDWaitCells``).
@Observable @MainActor final class IDWaitCell {
    var revision: UInt64 = 0
}
