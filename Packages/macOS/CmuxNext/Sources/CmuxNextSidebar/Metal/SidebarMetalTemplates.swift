import AppKit

/// The row views the Metal list draws from (`SidebarMetalList.draw`): one per row it drew lately, each standing for its
/// row, so laying a row out again (its hover, a status, a title) changes only what changed in its view, as today's row
/// views do. One shared view per row class took every field of each row it drew in turn, so AppKit laid out and
/// displayed all of it again for every row: 60% of the Metal rows' layout in the n5000 drag profile on cmux19.
///
/// At most `limit` views (about two screens of rows, the held rows' reach): past it, the least recently drawn row's
/// view of the same class stands for the next row, as the shared view did.
@MainActor final class SidebarMetalTemplates {
    static let limit = 96

    /// Views made, kept for their own row, and taken from another row.
    private(set) var made = 0, kept = 0, retaken = 0

    private var views: [SidebarRowKey: SidebarRowView] = [:]
    private var lastUse: [SidebarRowKey: Int] = [:]
    private var clock = 0

    var count: Int { views.count }

    /// The template `key`'s row drew from last, if it still has one (tests).
    func existing(_ key: SidebarRowKey) -> SidebarRowView? { views[key] }

    /// `key`'s view: its own when it has one, else the least recently drawn one of its class past `limit`, else a new
    /// one (`make`). `retake` makes a view taken from another row stand for `key` (its key and callbacks).
    func view(for key: SidebarRowKey, of rowClass: SidebarRowView.Type, make: () -> SidebarRowView,
              retake: (SidebarRowView) -> Void) -> SidebarRowView {
        clock += 1
        defer { lastUse[key] = clock }
        if let own = views[key], type(of: own) == rowClass {
            kept += 1
            return own
        }
        if let stale = views.removeValue(forKey: key) { stale.removeFromSuperview() }
        if views.count >= Self.limit {
            let oldest = views.filter { type(of: $0.value) == rowClass }.min { lastUse[$0.key, default: 0] < lastUse[$1.key, default: 0] }
            if let (from, view) = oldest {
                views[from] = nil
                lastUse[from] = nil
                views[key] = view
                retaken += 1
                retake(view)
                return view
            }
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

    /// Every view out of the shelf (the Metal list detached).
    func removeAll() {
        for view in views.values { view.removeFromSuperview() }
        views.removeAll()
        lastUse.removeAll()
    }
}
