import CmuxNextWakeups
import Observation

/// One observable cell per workspace id (the public id `ws_…`, or the key) that a wait reads
/// (main-thread-scheduling.md section 3, O9: "wait on the one id (a per-id cell), not on the list"). A lookup by id that a wait re-runs under observation reads
/// its id's cell (``read(_:)``), and the index touches the cell each time it keys a workspace under that id or drops it
/// (``touch(_:)``). A wait for one id is woken by that id only: never by a change of another workspace, and never by
/// a walk of the list.
///
/// Every read makes its id's cell, tracked or not (a lookup cannot tell), and a touch removes it: the observers of a
/// touched cell are woken, and one that runs again reads a new cell. So a lookup of an id the store never holds (a
/// closed workspace, another machine's workspace) left its cell for the life of the app. The map is bounded instead:
/// when it passes ``bound``, the next main-thread turn touches every cell once and empties the map (``clear()``). Each
/// reader that waits wakes once and reads again; an untracked lookup's cell goes. The clear runs in its own turn, never
/// inside a tracked computation: such a computation registers on the cells it read only when it ends, so a cell
/// touched and dropped while it ran would hold its registration and never wake it.
///
/// The bound follows the readers that read again after a clear (``readAgain``): twice that many, at least
/// ``leastBound``. So a session with more live waits than that does not clear on every turn (each clear wakes
/// them all, and they read their cells again), and a clear costs O(1) per read made since the last one.
@MainActor final class IDWaitCells<ID: Hashable> {
    private var cells: [ID: IDWaitCell] = [:]
    /// The cells the last clear touched: a read of one of them is a reader that read again (counted in
    /// ``readAgain``); it takes the cell back. The next clear drops the rest, which no reader observes (the clear woke
    /// every observer they had, and one that read again took its cell back).
    private var cleared: [ID: IDWaitCell] = [:]
    /// How many cells the map holds before the next main-thread turn clears it.
    private(set) var bound: Int
    /// The least ``bound``.
    let leastBound: Int
    /// Reads of a cell the last clear touched, since that clear: the live readers.
    private var readAgain = 0
    private var clearQueued = false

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
        if let kept = cells[id] {
            cell = kept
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

    /// Clears the map on the next main-thread turn (once, however many reads pass the bound before it).
    private func clearLater() {
        guard !clearQueued else { return }
        clearQueued = true
        MainDelivery().later { [weak self] in self?.clear() }
    }

    /// Touches every cell once and empties the map. The maps are set before the first touch: an observer that reads
    /// again inside the touch finds its cell in `cleared` and takes it back.
    private func clear() {
        clearQueued = false
        guard cells.count > bound else { return }
        bound = max(leastBound, 2 * readAgain)
        readAgain = 0
        let touched = cells
        cleared = touched
        cells = [:]
        for cell in touched.values { cell.revision &+= 1 }
    }
}

/// The observable counter of one id (``IDWaitCells``).
@Observable @MainActor final class IDWaitCell {
    var revision: UInt64 = 0
}
