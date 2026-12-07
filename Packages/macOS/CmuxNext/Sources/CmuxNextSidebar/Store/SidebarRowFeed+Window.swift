/// A flush maps what the list draws first, whatever else waits.
///
/// A change every row's mapping reads marks every row of the window dirty. A flush that takes the oldest
/// ``flushRowBudget`` rows keeps the frame short, but in a window of 2,000 workspaces a row in view then waits up to
/// 32 frames for its turn, and a row scrolled into view in that time is drawn as it was before the change. So:
///
/// - Each flush maps every dirty row the list draws (``window``'s `drawn`: the rows it has views for or is about
///   to), then ``flushRowBudget`` of the others: first the rows a header in view counts (`counted`: a group's
///   members, whose unread total and state its header draws), then the oldest. Its cost follows what is on screen,
///   never the workspaces the window holds, and the rows on screen wait for no other row.
/// - While rows wait (``isBehind``), the list asks for a row before it hands it to a view (``mapNow(_:)``): a row that
///   comes into view by a scroll, a reveal, a fold or a reload is mapped first, then drawn.
/// - The rest map in the next frames, oldest change first: `ceil(waiting / flushRowBudget)` frames at most. A row
///   that changes again while it waits hears nothing more and maps once, with its last content.
///
/// With no rows waiting (fewer than the budget changed, the common frame) nothing here runs differently from a plain
/// flush: every dirty row maps in the frame after its change.
extension SidebarRowFeed {
    /// A flush left rows waiting for a later frame.
    public var isBehind: Bool { behind }

    /// Whether `id`'s row changed and waits behind a flush: what the feed holds for it is older than its store.
    public func waits(_ id: WorkspaceID) -> Bool { behind && dirty.contains(id) }

    /// Maps the rows of `ids` that wait, now, in one batch, and reports the changed ones as a flush does
    /// (``onChange``). The rows that do not wait cost one set lookup each.
    public func mapNow(_ ids: [WorkspaceID]) {
        guard behind else { return }
        flush(ids)
    }

    /// The rows this flush maps, taken out of the dirty rows; nil when it maps none. A frame's flush (`asked` nil)
    /// takes the window's rows and the oldest others and schedules the next frame's flush while rows wait; an asked
    /// one takes the asked rows only and leaves the frame's flush as scheduled.
    func takeDue(_ asked: [WorkspaceID]?) -> [WorkspaceID]? {
        if let asked {
            let ids = take(asked)
            return ids.isEmpty ? nil : ids
        }
        guard !dirty.isEmpty else {
            (flushScheduled, behind) = (false, false)
            return nil
        }
        let window = window?()
        var ids = take(window?.drawn ?? [])
        let counted = take(window?.counted ?? [], atMost: Self.flushRowBudget)
        ids += counted + dirty.take(Self.flushRowBudget - counted.count)
        flushScheduled = !dirty.isEmpty
        behind = flushScheduled
        if flushScheduled { schedule { [weak self] in self?.flush() } }
        return ids
    }

    /// The dirty rows among `ids`, each once, taken out; `limit` of them at most.
    private func take(_ ids: [WorkspaceID], atMost limit: Int = .max) -> [WorkspaceID] {
        var taken: [WorkspaceID] = []
        for id in ids where dirty.contains(id) {
            guard taken.count < limit else { break }
            dirty.remove(id)
            taken.append(id)
        }
        return taken
    }
}
