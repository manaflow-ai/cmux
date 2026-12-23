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

    /// What the screen shows now: the visible slots no shown view or presented Metal row fills, the rows both draw,
    /// and whether the presented Metal frame sits at another scroll offset than the views (`ListBenchScreen`).
    func screenCheck() -> ListBenchScreen
    /// The check as r21's meter made it (66c1ef3f): against the newest frame whose present callback came back. Kept
    /// beside `screenCheck` (the `v1*` counters) so one run shows what the meter alone changes.
    func calledBackScreenCheck() -> ListBenchScreen
    /// Whether a frame the list owes the screen is still not drawn (the Metal list's next frame is due).
    var frameDue: Bool { get }
    /// The serial of the newest frame the list made (`ListSurface.frameSerial`), 0 for a list of views.
    var madeSerial: Int { get }
    /// Whether the list's frames are presented inside the main thread's commit (a Metal list drawing on the main
    /// thread with `presentsWithTransaction`): a frame made before a commit shows with it, as the views do.
    var presentsWithCommit: Bool { get }
    /// Starts and ends logging the frames that reached the screen (a Metal list's presents); nil for a list of views,
    /// whose frames reach the screen with the main thread's commits.
    func beginPresents()
    func endPresents() -> ListPresentLog.Taken?
}

/// One check of what the screen shows (``ListBenchSubject/screenCheck()``).
public struct ListBenchScreen: Equatable, Sendable {
    /// Visible row slots that show nothing: no shown row view and no row in the frame on screen.
    public var blank = 0
    /// Visible rows drawn twice: by a shown row view and by the frame on screen.
    public var doubled = 0
    /// The frame on screen sits at another scroll offset than the list's views.
    public var lagging = false
    /// ... while a row view shows in the viewport, so the two are visibly apart.
    public var viewLagging = false

    public init(blank: Int = 0, doubled: Int = 0, lagging: Bool = false, viewLagging: Bool = false) {
        self.blank = blank
        self.doubled = doubled
        self.lagging = lagging
        self.viewLagging = viewLagging
    }
}

public extension ListBenchSubject {
    func screenCheck() -> ListBenchScreen { ListBenchScreen(blank: blankSlots()) }
    func calledBackScreenCheck() -> ListBenchScreen { screenCheck() }
    var frameDue: Bool { false }
    var madeSerial: Int { 0 }
    var presentsWithCommit: Bool { false }
    func beginPresents() {}
    func endPresents() -> ListPresentLog.Taken? { nil }
}
#endif
