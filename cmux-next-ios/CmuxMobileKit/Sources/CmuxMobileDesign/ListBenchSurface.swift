// DEBUG and Demo builds only: the list bench's view of a list renderer (CMUX_LIST_BENCH, CmuxMobileShell's
// WorkspacesListBench; ~/Development/reports/metal-sidebar/PLAN.md "Bench contract").
#if DEBUG && os(iOS)
import QuartzCore
import UIKit

/// What the list bench needs from whichever view draws the Workspaces list: today's collection view
/// (renderer `old`) or a Metal view (renderer `metal`). The bench feeds both the same rows through the same
/// store, moves the list through `scrollView` each display tick, and reads blank slots and counters here, so
/// the two renderers' numbers compare like with like.
///
/// A Metal list registers itself while it is on screen:
///
///     ListBenchSurfaces.register("workspaces", renderer: "metal") { [weak self] in self }
///
/// and the bench, launched with `CMUX_LIST_BENCH_RENDERER=metal`, drives it. The old list needs no code: the
/// bench builds its surface from the hooks the collection already gives `ListApplyProbe`.
@MainActor
public protocol ListBenchSurface: AnyObject {
    /// The scroll view whose offset the bench moves (a Metal host's transparent physics scroll view).
    var benchScrollView: UIScrollView? { get }
    /// This frame's row slots in the viewport: how many there are, and how many show no row content (a slot
    /// with no configured cell, a hole in the viewport between rows, a row not yet drawn).
    func benchSlots() -> ListBenchSlots
    /// The workspace ids of the rows on screen, top to bottom (the collapse and pin phases act on rows in view).
    func benchVisibleRowIDs() -> [String]
    /// Counters the renderer keeps (rows configured, laid out, quads, atlas pages, sync layouts...), read and
    /// reset once a phase.
    func benchTakeCounters() -> [String: Double]
    /// The presentation times (`CAMetalDrawable.presentedTime`) of frames shown since the last call, when the
    /// renderer knows them; empty: the bench uses display-link timestamps.
    func benchTakePresentedTimes() -> [CFTimeInterval]
    /// Scrolls the workspace's row to the top of the part the bars leave clear, at once, the way the list's own
    /// `scrollTo(atTop:)` does; false when the list has no such row. A still of the list's middle shows the same rows
    /// in both lists this way: a place given as a fraction of the content height lands on other rows, since each
    /// list estimates the rows it has not laid out its own way.
    func benchScrollToRow(_ workspaceID: String) -> Bool
    /// Whether the list is mid-animation this frame (rows sliding, fading, a fold, a lift settling). The bench counts
    /// these frames a phase on both lists: a list that does not animate (Reduce Motion left on in a slot, an
    /// animation flag off) is caught, not measured against one that does.
    func benchIsAnimating() -> Bool
}

extension ListBenchSurface {
    public func benchTakeCounters() -> [String: Double] { [:] }
    public func benchTakePresentedTimes() -> [CFTimeInterval] { [] }
    public func benchScrollToRow(_ workspaceID: String) -> Bool { false }
    public func benchIsAnimating() -> Bool { false }
}

/// One frame's row slots in the viewport.
public struct ListBenchSlots: Equatable, Sendable {
    public var slots: Int
    public var blank: Int
    /// Points of the viewport no row or header covered (the old list's holes while pages come in).
    public var uncoveredPt: Double
    public init(slots: Int, blank: Int, uncoveredPt: Double = 0) {
        self.slots = slots
        self.blank = blank
        self.uncoveredPt = uncoveredPt
    }
}

/// Where a list renderer offers itself to the bench, by list name and renderer.
@MainActor
public enum ListBenchSurfaces {
    private static var providers: [String: () -> ListBenchSurface?] = [:]

    /// `list`: `workspaces`; `renderer`: `old` or `metal`. The newest registration wins.
    public static func register(_ list: String, renderer: String, _ provider: @escaping () -> ListBenchSurface?) {
        providers["\(list).\(renderer)"] = provider
    }

    public static func surface(_ list: String, renderer: String) -> ListBenchSurface? {
        providers["\(list).\(renderer)"]?()
    }
}
#endif
