import CmuxMobileModel
import Foundation

/// The Workspaces list shows its workspaces a page at a time: the first `size` of them in the
/// list's own order, and `size` more each time the list nears its end (`WorkspacesListController`
/// asks). What a structure change costs (the row models, the plan, the collection's apply) then
/// follows the pages shown, not how many workspaces the Macs hold: 2,000 rows cost about 80 ms a
/// change on an iPhone 16 Plus (2026-12-04), most of it the collection's own apply.
///
/// A page counts workspaces, not rows on screen: a collapsed group counts every workspace in it,
/// though only its header draws, and a title, a header or a Mac's line counts nothing. A closed
/// Mac fold counts nothing either (its rows are not in the list until it opens).
public struct WorkspacesListPages: Equatable, Sendable {
    /// Workspaces a page.
    public static let size = 100
    /// A stress bench run asked for every workspace at once (`PerfTools.Load.wholeList`): never
    /// stored, so an app that ends mid-run comes back paged.
    @MainActor public static var benchShowsAll = false

    /// Workspaces the pages shown still have room for.
    public private(set) var left: Int
    /// A workspace was left out: the list ends there, and there is more to show.
    public private(set) var cut = false

    /// `limit`: how many workspaces to show (nil: all of them).
    public init(limit: Int?) {
        left = max(0, limit ?? .max)
    }

    /// Whether a run of `count` workspaces may start (its header may draw): not after the cut, and
    /// not with no room left for its first row. An empty run costs nothing and still shows.
    public mutating func opens(_ count: Int) -> Bool {
        guard !cut else { return false }
        if count > 0, left == 0 { cut = true }
        return !cut
    }

    /// The rows of `list` there is room for. The first one left out cuts the list there.
    public mutating func take<Row>(_ list: [Row]) -> ArraySlice<Row> {
        guard !cut else { return [] }
        let shown = min(left, list.count)
        left -= shown
        if shown < list.count { cut = true }
        return list.prefix(shown)
    }

    /// A collapsed group: its `hidden` workspaces count, and its header alone shows them all, so
    /// more of them than there was room for cuts nothing.
    public mutating func count(_ hidden: Int) {
        guard !cut else { return }
        left -= min(left, hidden)
    }

    /// The fewest whole pages that show workspace `id` (Reveal Workspace in List), given the list's
    /// workspaces as the runs it shows them in, in order; nil when no run holds it.
    public static func limit(toShow id: String, in runs: [[Workspace]]) -> Int? {
        var before = 0
        for run in runs {
            if let index = run.firstIndex(where: { $0.id == id }) {
                return pages(for: before + index + 1) * size
            }
            before += run.count
        }
        return nil
    }

    /// Pages that hold `count` workspaces (one at least).
    public static func pages(for count: Int) -> Int {
        max(1, (count + size - 1) / size)
    }
}
