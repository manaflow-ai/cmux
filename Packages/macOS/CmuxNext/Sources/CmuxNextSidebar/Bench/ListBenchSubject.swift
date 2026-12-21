#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxMetalListCore

/// The list under test of the Mac list bench (`ListBenchDriver`): the seam that lets one driver measure today's
/// sidebar list (`renderer` `old`, ``SidebarListBenchSubject``) and the Metal list (`metal`) with the same fixtures,
/// the same phases and the same numbers (reports/metal-sidebar/PLAN.md, "Bench contract").
///
/// Every call runs on the main thread, as a person's input and the app's updates do. A subject does the work the app
/// does for the same change (the model write, the list's own reload, splice or animation), nothing more and nothing
/// less, so the driver's frame times are the list's.
@MainActor
public protocol ListBenchSubject: AnyObject {
    /// `old` (today's views) or `metal`.
    var renderer: String { get }
    /// The view the bench's display link follows (its window's screen) and whose window it reads.
    var hostView: NSView { get }

    /// Shows `fixture` as the app would after a launch or a space switch to it (a structural set of every row).
    func load(_ fixture: ListFixture)
    /// One `ListUpdateScript` tick's changes, applied as the app applies a row's new content.
    func apply(_ changes: [ListUpdateScript.Change])

    /// The list's scrollable height and the visible height, points.
    var contentHeight: CGFloat { get }
    var viewportHeight: CGFloat { get }
    /// The scroll offset from the top, points. A set moves the clip and the list realizes rows for it, as at any
    /// scroll; it skips the scroll wheel's own path (event phases, momentum, responsive scrolling), the same for every
    /// list under the bench.
    var scrollOffset: CGFloat { get set }

    /// Groups with a header in the viewport now, top to bottom, with whether each is folded.
    func visibleGroups() -> [(id: String, collapsed: Bool)]
    /// Folds or opens a group as a click on its header does (animated when the list animates folds).
    func setGroup(_ id: String, collapsed: Bool)
    /// Workspaces with a row in the viewport now, top to bottom (pinned ones included).
    func visibleWorkspaces() -> [(id: String, pinned: Bool)]
    /// Pins or unpins a workspace as the app does when its pin lands.
    func setPinned(_ id: String, pinned: Bool)
    /// Adds a workspace (after `after`, in its group) or removes one, as a create or a close shows.
    func insert(_ workspace: ListFixture.Workspace, after: String?)
    func remove(_ id: String)

    /// Lifts the row of `id` through the list's own drag path (press, lift). False when it is not on screen.
    func dragLift(_ id: String) -> Bool
    /// Moves the held pointer to `y` points from the viewport's top (the list autoscrolls near its edges).
    func dragMove(viewportY y: CGFloat)
    /// Drops the held row where it is.
    func dragDrop()
    /// Ends whatever the drop left (a landing, a settle) so the next phase starts clean.
    func dragFinish()

    /// Visible row slots that show no row content now (a laid-out row in the viewport with no drawn view).
    func blankSlots() -> Int
    /// Visible rows with content now.
    func drawnRows() -> Int
    /// Work counters since the last call (rows configured, laid out, model sets...); each call resets them.
    func takeCounters() -> [String: Double]
}
#endif
