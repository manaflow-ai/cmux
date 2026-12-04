/// The rows of a ``SidebarRowFeed`` waiting for its flush, in the order they changed. A flush takes the oldest first,
/// ``SidebarRowFeed/flushRowBudget`` at most (`take`); the rest wait for the next frame's flush.
struct SidebarDirtyRows {
    private var members: Set<WorkspaceID> = []
    /// `members` in the order they joined, from `head` on; an id that left `members` since is skipped. Every id that
    /// joins is appended, so each member has an entry at or after `head`.
    private var order: [WorkspaceID] = []
    private var head = 0

    var isEmpty: Bool { members.isEmpty }

    func contains(_ id: WorkspaceID) -> Bool { members.contains(id) }

    mutating func insert(_ id: WorkspaceID) {
        if members.insert(id).inserted { order.append(id) }
    }

    mutating func remove(_ id: WorkspaceID) { members.remove(id) }

    mutating func subtract(_ ids: some Sequence<WorkspaceID>) { members.subtract(ids) }

    mutating func removeAll() {
        members.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        head = 0
    }

    /// The oldest `budget` rows at most, taken out.
    mutating func take(_ budget: Int) -> [WorkspaceID] {
        var ids: [WorkspaceID] = []
        ids.reserveCapacity(min(budget, members.count))
        while ids.count < budget, head < order.count {
            let id = order[head]
            head += 1
            if members.remove(id) != nil { ids.append(id) }
        }
        if members.isEmpty || head >= order.count {
            order.removeAll(keepingCapacity: true)
            head = 0
        } else if head * 2 > order.count {
            order.removeFirst(head)
            head = 0
        }
        return ids
    }
}

extension SidebarRowFeed {
    /// The rows one flush maps at most. A change every row's mapping reads (one value all rows share) marks every row
    /// dirty at once, and one flush mapped them all in one frame: each map drops its row's last observation and arms a
    /// new one, so the frame's cost grew with the rows of the window (hang 38be7226a4: 2.4 s on the main thread in
    /// `SidebarRowFeed.map`, cancelling observations). A sidebar draws about 29 rows: a frame maps at most this many,
    /// the oldest changes first, and the next frames map the rest.
    public static let flushRowBudget = 64
}
