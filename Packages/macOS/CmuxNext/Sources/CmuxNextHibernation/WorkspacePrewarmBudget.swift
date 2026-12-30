package import CmuxNextCompat

/// How much a warm-up intent may make ahead of a click (plans/cmux-next/workspace-prewarm-DESIGN.md). Pure.
///
/// A rest on a sidebar row, an arrow-key step, a rest on a pane tab or a screen tab is a guess at the next show.
/// Each guess is paid for in memory, so the budget shrinks with memory pressure, Low Power Mode and a small Mac,
/// and every tier has a hard cap:
/// - `mounts`: workspaces whose view (tree, panes, strips) is built and mounted off screen by a warm-up only, never
///   shown yet. Past it the oldest goes (first in, first out, as Chrome's hover prerenders).
/// - `contents`: tabs one intent may make content for (a terminal surface, a page): the tabs the click shows.
///   A made terminal surface joins the one LRU of hidden surfaces (`WarmSetBudget`), so it never grows that set.
/// - `neighborRadius`: sidebar rows on each side of the intent, and strip tabs on each side of a hovered tab,
///   whose shown terminals start their daemon attach ahead (a socket and a replay, no surface).
/// - `attaches`: attachments one intent may start ahead (`TerminalAttachAhead` caps all of them at 16 too).
package nonisolated struct WorkspacePrewarmBudget: Equatable, Sendable {
    /// A warm-up that was not shown within this long goes again (a premounted view, an attachment ahead).
    package static let grace: Duration = .seconds(30)

    package let mounts: Int
    package let contents: Int
    package let neighborRadius: Int
    package let attaches: Int

    package init(mounts: Int, contents: Int, neighborRadius: Int, attaches: Int) {
        self.mounts = max(0, mounts)
        self.contents = max(0, contents)
        self.neighborRadius = max(0, neighborRadius)
        self.attaches = max(0, attaches)
    }

    /// Nothing ahead.
    package static let none = WorkspacePrewarmBudget(mounts: 0, contents: 0, neighborRadius: 0, attaches: 0)

    /// - Parameters:
    ///   - pressure: the system's memory pressure. A warning keeps one content and two attachments per intent and
    ///     no premounted view; critical makes nothing.
    ///   - lowPower: Low Power Mode: one premounted view, two contents, no neighbors.
    ///   - physicalBytes: under 16 GiB one premounted view at most.
    package init(pressure: MemoryPressureLevel, lowPower: Bool, physicalBytes: UInt64) {
        let small = physicalBytes < 16 << 30
        switch pressure {
        case .critical:
            self = .none
        case .warning:
            self.init(mounts: 0, contents: 1, neighborRadius: 0, attaches: 2)
        case .normal where lowPower:
            self.init(mounts: 1, contents: 2, neighborRadius: 0, attaches: 2)
        case .normal:
            self.init(mounts: small ? 1 : 2, contents: 4, neighborRadius: 1, attaches: 6)
        }
    }

    /// The same budget with the app's own load in it, so warming never adds to a Mac that is already short:
    /// - `footprintBytes` (the app's `phys_footprint`): past a quarter of physical memory the warning tier (no
    ///   premounted view), past a third nothing. The system's pressure level comes late on a Mac with free memory
    ///   while this app alone grows; this is the app's own brake.
    /// - `thermal`: serious keeps the Low Power tier (warming costs CPU and GPU too), critical makes nothing.
    package func limited(footprintBytes: UInt64, physicalBytes: UInt64, thermal: WorkspacePrewarmHeat) -> WorkspacePrewarmBudget {
        guard physicalBytes > 0 else { return self }
        if footprintBytes >= physicalBytes / 3 || thermal == .critical { return .none }
        var result = self
        if footprintBytes >= physicalBytes / 4 { result = result.atMost(WorkspacePrewarmBudget(mounts: 0, contents: 1, neighborRadius: 0, attaches: 2)) }
        if thermal == .serious { result = result.atMost(WorkspacePrewarmBudget(mounts: 1, contents: 2, neighborRadius: 0, attaches: 2)) }
        return result
    }

    /// Each tier at most `cap`'s.
    package func atMost(_ cap: WorkspacePrewarmBudget) -> WorkspacePrewarmBudget {
        WorkspacePrewarmBudget(mounts: min(mounts, cap.mounts), contents: min(contents, cap.contents),
                               neighborRadius: min(neighborRadius, cap.neighborRadius), attaches: min(attaches, cap.attaches))
    }

    /// The row one further from `previous` past `id` when `previous` is the row right beside `id` in `order` (a step's
    /// direction of travel); nil otherwise (a jump, the list's end, no previous).
    package static func ahead<ID: Equatable>(of id: ID, from previous: ID?, in order: [ID]) -> ID? {
        guard let previous, let at = order.firstIndex(of: id), let from = order.firstIndex(of: previous), abs(at - from) == 1 else { return nil }
        let next = at + (at - from)
        return order.indices.contains(next) ? order[next] : nil
    }

    /// The rows `radius` steps before and after `id` in `order` (nearest first, the row after before the row before:
    /// a pointer moving down the list is the usual way), never `id` itself. Empty when `id` is not listed.
    package static func neighbors<ID: Equatable>(of id: ID, in order: [ID], radius: Int) -> [ID] {
        guard radius > 0, let at = order.firstIndex(of: id) else { return [] }
        var result: [ID] = []
        for step in 1...radius {
            for index in [at + step, at - step] where order.indices.contains(index) && order[index] != id && !result.contains(order[index]) {
                result.append(order[index])
            }
        }
        return result
    }
}

/// The warm-ups a window made and has not shown yet, oldest first (plans/cmux-next/workspace-prewarm-DESIGN.md).
/// Pure bookkeeping: the window owns the views, this decides which go.
package nonisolated struct WorkspacePrewarmLedger: Sendable {
    private(set) package var entries: [(id: String, at: ContinuousClock.Instant)] = []
    private var known: Set<String> = []

    package init() {}

    package var ids: [String] { entries.map(\.id) }

    package func contains(_ id: String) -> Bool { known.contains(id) }

    /// `id` was warmed at `now` (again: its grace starts over). Returns the ids to let go so at most `capacity` (1 or
    /// more) stay, oldest first, never `id`.
    package mutating func add(_ id: String, at now: ContinuousClock.Instant, capacity: Int) -> [String] {
        if !known.insert(id).inserted {
            entries.removeAll { $0.id == id }
        }
        entries.append((id, now))
        let over = entries.count - max(capacity, 1)
        guard over > 0 else { return [] }
        let gone = entries.prefix(over).map(\.id)
        for id in gone { known.remove(id) }
        entries.removeFirst(over)
        return gone
    }

    /// `id` showed or went: it is no longer a warm-up.
    package mutating func remove(_ id: String) {
        guard known.remove(id) != nil else { return }
        entries.removeAll { $0.id == id }
    }

    /// Takes out every id `matches` picks, returning them.
    package mutating func remove(where matches: (String) -> Bool) -> [String] {
        guard !entries.isEmpty else { return [] }
        var gone: [String] = []
        var kept: [(id: String, at: ContinuousClock.Instant)] = []
        kept.reserveCapacity(entries.count)
        for entry in entries {
            if matches(entry.id) {
                gone.append(entry.id)
                known.remove(entry.id)
            } else {
                kept.append(entry)
            }
        }
        if !gone.isEmpty { entries = kept }
        return gone
    }

    /// The ids whose grace ended at `now`, taken out, and when the next grace ends (nil: none left).
    package mutating func expire(at now: ContinuousClock.Instant, grace: Duration) -> (gone: [String], next: ContinuousClock.Instant?) {
        guard !entries.isEmpty else { return ([], nil) }
        var gone: [String] = []
        var kept: [(id: String, at: ContinuousClock.Instant)] = []
        kept.reserveCapacity(entries.count)
        var nextDeadline: ContinuousClock.Instant?
        for entry in entries {
            if now - entry.at >= grace {
                gone.append(entry.id)
                known.remove(entry.id)
            } else {
                kept.append(entry)
                let deadline = entry.at + grace
                if let current = nextDeadline {
                    if deadline < current { nextDeadline = deadline }
                } else {
                    nextDeadline = deadline
                }
            }
        }
        if !gone.isEmpty { entries = kept }
        return (gone, nextDeadline)
    }
}
