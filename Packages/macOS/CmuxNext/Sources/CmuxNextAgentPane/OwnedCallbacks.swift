// Moved from AcpmuxChatWindows.swift (file budget).

/// Callbacks that run while their owner lives (a weak owner per callback). Adding one is O(1) amortized
/// (entries whose owner is gone are dropped once they could be half of what is held, not on every add),
/// and running them costs the live callbacks plus the dead entries it drops once. The held entries stay
/// bounded by the live owners, so a window's diffs (``AcpmuxChatWindows/apply(_:)``, one run per message)
/// cost what its live readers cost, not every reader it ever had.
@MainActor
struct OwnedCallbacks<Callback> {
    private struct Entry {
        weak var owner: AnyObject?
        let callback: Callback
    }

    private var entries: [Entry] = []
    /// The held count at which the next add drops the entries whose owner is gone.
    private var sweepAt = 16

    var isEmpty: Bool { entries.isEmpty }
    var held: Int { entries.count }
    var live: Int { entries.reduce(0) { $1.owner == nil ? $0 : $0 + 1 } }

    mutating func add(_ owner: AnyObject, _ callback: Callback) {
        if entries.count >= sweepAt {
            entries.removeAll { $0.owner == nil }
            sweepAt = max(16, entries.count * 2)
        }
        entries.append(Entry(owner: owner, callback: callback))
    }

    /// The callbacks whose owner lives, in the order they were added (a copy: a callback may add another).
    /// The same pass drops the entries whose owner is gone.
    mutating func callbacks() -> [Callback] {
        guard !entries.isEmpty else { return [] }
        entries.removeAll { $0.owner == nil }
        return entries.map(\.callback)
    }
}
