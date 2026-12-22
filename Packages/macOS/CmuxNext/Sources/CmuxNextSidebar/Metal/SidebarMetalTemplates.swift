import AppKit

/// The row views the Metal list draws from (`SidebarMetalList.draw`): one per row it drew lately, each standing for its
/// row, so laying a row out again (its hover, a status, a title) changes only what changed in its view, as today's row
/// views do. One shared view per row class took every field of each row it drew in turn, so AppKit laid out and
/// displayed all of it again for every row: 60% of the Metal rows' layout in the n5000 drag profile on cmux19.
///
/// A row with no view takes the least recently drawn view of its class whose row is off screen (`free`), as a row the
/// list realizes takes the view of a row that left: a fling over 50 rows made a view for each row it brought in, the
/// costliest frames of the n50 fling on cmux19 (CPU p95 old 14.9 ms, Metal 18.4), and the shelf grew to `limit` views
/// whose layers every commit walked. A new view only when none is free, and at most `limit` views (about two screens
/// of rows): past it, the least recently drawn one of the class, free or not.
@MainActor final class SidebarMetalTemplates {
    static let limit = 96
    /// Spare views held at most (`stock`), all classes together.
    static let spareLimit = 16

    /// Views made, kept for their own row, and taken from another row.
    private(set) var made = 0, kept = 0, retaken = 0
    /// Spare views made while the list idled, and rows that took one instead of a new view.
    private(set) var sparesMade = 0, sparesTaken = 0
    /// What the stock was last found full for (`SidebarMetalList.stockSparesWhenIdle`: the clip, the layout, the views
    /// made and taken), so an idle turn after a change that brings no row near (a streamed status) looks at nothing.
    /// Each idle turn looked: n500 stream CPU p95 old 4.7 ms, Metal 10.9 (cmux19).
    var stockedFor: [Double]?
    /// Looks for rows that want spares (`SidebarMetalList.stockSpare`).
    private(set) var stockLooks = 0

    private var spares: [ObjectIdentifier: [SidebarRowView]] = [:]

    private var views: [SidebarRowKey: SidebarRowView] = [:]
    private var lastUse: [SidebarRowKey: Int] = [:]
    private var clock = 0

    var count: Int { views.count }

    /// The template `key`'s row drew from last, if it still has one (tests).
    func existing(_ key: SidebarRowKey) -> SidebarRowView? { views[key] }

    /// `key`'s view: its own when it has one, else the least recently drawn one of its class whose row is `free` (off
    /// screen), else the least recently drawn one of its class past `limit`, else a new one (`make`). `retake` makes a
    /// view taken from another row stand for `key` (its key and callbacks).
    func view(for key: SidebarRowKey, of rowClass: SidebarRowView.Type, free: (SidebarRowKey) -> Bool,
              make: () -> SidebarRowView, retake: (SidebarRowView) -> Void) -> SidebarRowView {
        clock += 1
        defer { lastUse[key] = clock }
        if let own = views[key], type(of: own) == rowClass {
            kept += 1
            return own
        }
        if let stale = views.removeValue(forKey: key) { stale.removeFromSuperview() }
        let full = views.count >= Self.limit
        // The views of the class, least recently drawn first, asked `free` (a row's frame against the reach) only until
        // one is: every view of the class was asked it for each row drawn (n5000 over-list fling on cmux19).
        let ofClass = views.filter { type(of: $0.value) == rowClass }.map { (key: $0.key, view: $0.value) }
            .sorted { lastUse[$0.key, default: 0] < lastUse[$1.key, default: 0] }
        if let (from, view) = ofClass.first(where: { full || free($0.key) }) {
            views[from] = nil
            lastUse[from] = nil
            views[key] = view
            retaken += 1
            retake(view)
            return view
        }
        // A spare made while the list idled, laid out once already: a fling's first frames made a view for each row
        // they brought in before any row left the reach (n50 over-list fling on cmux19: 7 views made, CPU p95 old
        // 14.0 ms, Metal 22.9; the same fling with the views made, 15.4).
        if let spare = spares[ObjectIdentifier(rowClass)]?.popLast() {
            spare.isHidden = false
            views[key] = spare
            sparesTaken += 1
            retake(spare)
            return spare
        }
        if full {
            if let (from, _) = lastUse.min(by: { $0.value < $1.value }) {
                views.removeValue(forKey: from)?.removeFromSuperview()
                lastUse[from] = nil
            }
        }
        let view = make()
        views[key] = view
        made += 1
        return view
    }

    /// Spare views held, all classes together.
    var spareCount: Int { spares.values.reduce(0) { $0 + $1.count } }

    /// How many views of each class a row with none could take now: the spares, and the views whose row is `free`.
    func availableByClass(free: (SidebarRowKey) -> Bool) -> [ObjectIdentifier: Int] {
        stockLooks += 1
        var counts: [ObjectIdentifier: Int] = [:]
        for (id, pile) in spares { counts[id, default: 0] += pile.count }
        for (key, view) in views where free(key) { counts[ObjectIdentifier(type(of: view)), default: 0] += 1 }
        return counts
    }

    /// Holds `view` (on the shelf, laid out once) for the next row of its class that has no view and none free; hidden,
    /// so commits skip its layers meanwhile.
    func stock(_ view: SidebarRowView) {
        view.isHidden = true
        spares[ObjectIdentifier(type(of: view)), default: []].append(view)
        sparesMade += 1
    }

    /// Every view out of the shelf (the Metal list detached).
    func removeAll() {
        for view in views.values { view.removeFromSuperview() }
        for view in spares.values.joined() { view.removeFromSuperview() }
        views.removeAll()
        spares.removeAll()
        lastUse.removeAll()
        stockedFor = nil
    }
}
