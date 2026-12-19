import CmuxMobileModel
import Foundation

/// The Workspaces list shows a window of its workspaces: a few pages of `size`, around what is on
/// screen. Near the window's end the next page comes in; a page far above the screen goes, and
/// comes back when the list is scrolled up to it (`WorkspacesListController.askForPages`). What a
/// structure change costs (the row models, the plan, the collection's apply) then follows the
/// window, not how many workspaces the Macs hold or how far the list was scrolled: 2,000 rows cost
/// about 80 ms a change on an iPhone 16 Plus (2026-12-04), most of it the collection's own apply.
///
/// A page counts workspaces, not rows on screen: a collapsed group counts every workspace in it,
/// though only its header draws, and a title, a header or a Mac's line counts nothing. A closed
/// Mac fold counts nothing either (its rows are not in the list until it opens).
///
/// The builder walks the list's order and asks, for each run of workspaces, whether its header
/// draws (`header`, `collapsed`) and which of its rows do (`take`).
public struct WorkspacesListPages: Equatable, Sendable {
    /// Workspaces a page.
    public static let size = 100
    /// A stress bench run asked for every workspace at once (`PerfTools.Load.wholeList`): never
    /// stored, so an app that ends mid-run comes back paged.
    @MainActor public static var benchShowsAll = false
    /// A window of pages that holds every workspace (a drag shows the whole list: any row can be reached).
    public static let wholeListPages = 1_000_000 / size

    /// Workspaces before the window still to pass over.
    public private(set) var skip: Int
    /// Workspaces the window still has room for.
    public private(set) var left: Int
    /// A workspace after the window was left out: the list ends there, and there is more to show.
    public private(set) var cut = false
    /// The place (0, 1, ...) in the list's order of the next workspace.
    public private(set) var position = 0
    /// Rows that draw and were passed over before the window (a collapsed group's are not rows),
    /// and rows the window took: with the list's rows in all, where the window is in the whole
    /// list (`WorkspacesListGeometry`).
    public private(set) var rowsBefore = 0
    public private(set) var rowsTaken = 0
    /// The first row of each page after the window's first, as `mark` was told (a page inside a
    /// collapsed group has none): where the list measures how far a page is from the screen.
    public private(set) var breaks: [String] = []
    private var nextBreak: Int

    /// `window`: the places of the workspaces to show (nil: all of them).
    public init(window: Range<Int>?) {
        let lower = max(0, window?.lowerBound ?? 0)
        skip = lower
        left = window.map { max(0, $0.upperBound - lower) } ?? .max
        nextBreak = window == nil ? .max : (lower / Self.size + 1) * Self.size
    }

    /// The first `limit` workspaces (nil: all of them).
    public init(limit: Int?) {
        self.init(window: limit.map { 0..<$0 })
    }

    /// Whether the header of a run of `count` workspaces draws: when the run starts inside the
    /// window (an earlier page holds the header of a run that started before it), with room for
    /// its first row. An empty run costs nothing and shows by its place alone. A run with rows
    /// and no room for one cuts the list there.
    public mutating func header(_ count: Int) -> Bool {
        guard !cut, skip == 0 else { return false }
        if count > 0, left == 0 { cut = true }
        return !cut
    }

    /// The rows of `list` inside the window. The first one left out after it cuts the list there.
    public mutating func take<Row>(_ list: [Row]) -> ArraySlice<Row> {
        guard !cut else { return [] }
        let passed = min(skip, list.count)
        skip -= passed
        let shown = min(left, list.count - passed)
        left -= shown
        if passed + shown < list.count { cut = true }
        position += passed + shown
        rowsBefore += passed
        rowsTaken += shown
        return list[passed..<(passed + shown)]
    }

    /// A collapsed group of `hidden` workspaces: whether its header draws. Every workspace in it
    /// counts, and its one header shows them all, so it draws wherever the group reaches into the
    /// window, and more of them than there was room for cuts nothing.
    public mutating func collapsed(_ hidden: Int) -> Bool {
        guard hidden > 0 else { return header(0) }
        guard !cut else { return false }
        if skip >= hidden {
            skip -= hidden
            position += hidden
            return false
        }
        guard left > 0 else {
            cut = true
            return false
        }
        left -= min(left, hidden - skip)
        skip = 0
        position += hidden
        return true
    }

    /// Notes row `id`, drawn at `place` in the list's order: the first row at or past each page's
    /// start is that page's break.
    public mutating func mark(_ id: String, at place: Int) {
        guard place >= nextBreak else { return }
        breaks.append(id)
        nextBreak = (place / Self.size + 1) * Self.size
    }

    /// The page (0, 1, ...) that holds workspace `id` (Reveal Workspace in List), given the
    /// list's workspaces as the runs it shows them in, in order; nil when no run holds it.
    public static func page(of id: String, in runs: [[Workspace]]) -> Int? {
        var before = 0
        for run in runs {
            if let index = run.firstIndex(where: { $0.id == id }) { return (before + index) / size }
            before += run.count
        }
        return nil
    }

    /// The window after the list asked to move its start and its end by whole pages
    /// (`WorkspacesListController.askForPages`): never before the first page, never empty.
    public static func moved(_ pages: Range<Int>, start: Int, end: Int) -> Range<Int> {
        let lower = max(0, pages.lowerBound + start)
        return lower..<max(lower + 1, pages.upperBound + end)
    }
}
