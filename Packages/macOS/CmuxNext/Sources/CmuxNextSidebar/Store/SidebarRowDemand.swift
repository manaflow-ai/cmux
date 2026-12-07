/// What a list asks its window's row feed before it draws a row (`SidebarListView+RowDemand`).
///
/// A row feed that is behind (``SidebarRowFeed/isBehind``: more rows changed in one frame than a flush maps) holds
/// rows older than their stores. The list has views for a few dozen rows; before it hands one of them a row, it asks
/// here, and the feed maps the row then (``SidebarRowFeed/mapNow(_:)``), so no view is ever given a row that waits.
/// A list with no feed (a space page, a test's list over a plain model) asks nothing.
@MainActor
final class SidebarRowDemand {
    /// The feed whose rows the list draws.
    weak var feed: SidebarRowFeed?
    /// Runs after an asked map changed which rows the model lists (the rows show again in the frame, not a turn later).
    var moved: (@MainActor () -> Void)?
    private var asking = 0

    /// A map the list asked for is running: a row patch it sends arrives inside the list's own drawing.
    var isAsking: Bool { asking > 0 }

    /// Whether any row waits (one read; a list that draws from a feed that keeps up does no more).
    var isBehind: Bool { feed?.isBehind ?? false }

    /// Maps the rows of `ids` that wait; false, at the cost of one lookup a row, when none does.
    @discardableResult
    func ask(_ ids: [WorkspaceID]) -> Bool {
        guard let feed, feed.isBehind else { return false }
        let due = ids.filter { feed.waits($0) }
        guard !due.isEmpty else { return false }
        asking += 1
        defer { asking -= 1 }
        feed.mapNow(due)
        return true
    }
}
