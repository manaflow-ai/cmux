// DEBUG and Demo builds only: the list rig's apply probe (verify/listperf/).
#if DEBUG
import Foundation

/// Tells the list rig each time a live list applies a change to its rows (the Workspaces and Feed
/// collections), so it can count applies per second and how long a store write waited for one.
@MainActor
public final class ListApplyProbe {
    public static let shared = ListApplyProbe()

    /// Set by the rig; nil (no cost but the check) otherwise.
    public var onApply: (@MainActor (_ list: String) -> Void)?

    /// A list shows other pages (`WorkspacesListPages`): the places of the workspaces it may show
    /// now, and whether it left some out after them. Set by the performance monitor.
    public var onPage: (@MainActor (_ list: String, _ places: Range<Int>, _ more: Bool) -> Void)?
    /// A change of pages moved the rows on screen by `points` (infinite: none of them is still
    /// listed), with the list's state then.
    public var onPageShift: (@MainActor (_ list: String, _ points: CGFloat, _ detail: String) -> Void)?
    /// A list reached the end of the rows it holds while more are left out after them (or the
    /// start, with rows before them): the scroll stopped at a page that had not come yet.
    public var onPageWall: (@MainActor (_ list: String, _ detail: String) -> Void)?
    /// A tap on the status bar brought a list's first page back and the list went to its top:
    /// scrolling there (`animated`), or at once.
    public var onTopJump: (@MainActor (_ list: String, _ animated: Bool) -> Void)?
    /// Set by the volatility bench: a list covered every row on screen with a picture of them
    /// that fades out over `seconds` (the rows under it change at once, unseen).
    public var onCrossfade: (@MainActor (_ list: String, _ seconds: TimeInterval) -> Void)?
    /// A list's scroll indicator was dragged to a place outside the pages it held: the rows there
    /// showed `ms` after the place was asked for.
    public var onSeek: (@MainActor (_ list: String, _ ms: Double) -> Void)?
    /// Sends a list to a place of the whole list (0 its top, 1 its end) as a finger dragging
    /// its scroll indicator does (the stress bench).
    public var seek: [String: @MainActor (CGFloat) -> Void] = [:]
    /// A list's scroll indicator as it is drawn now and the list's place among all its rows, as
    /// one line of `name=value` parts; nil while no indicator shows. The stress bench reads it
    /// twice a second and hands it on (`onIndicator`).
    public var indicator: [String: @MainActor () -> String?] = [:]
    /// Whether a finger holds a scroll indicator that is not the list's own (the list is then moved
    /// from code, by design: the reader watch measures no layout shift then). The list's own
    /// indicator the watch tells from the list's gesture.
    public var indicatorHeld: [String: @MainActor () -> Bool] = [:]
    public var onIndicator: (@MainActor (_ list: String, _ detail: String) -> Void)?
    /// The places of the workspaces each list's pages show now (nil: every row it has).
    public var pageWindow: [String: Range<Int>?] = [:]

    /// The rig scrolls the lists from code, which sets no dragging flag: while it runs, a list
    /// that moved in the last few frames counts as scrolling.
    public var codeDrivenScroll = false

    public init() {}

    public func applied(_ list: String) {
        orderSerial[list, default: 0] &+= 1
        onApply?(list)
    }

    /// Moves each time a list applies a change or shows another order (`applied`, `orderChanged`):
    /// what watches a list every frame reads its rows' order again only when this moved.
    public private(set) var orderSerial: [String: Int] = [:]

    /// The list showed another order outside an apply pass (a held order applied at rest).
    public func orderChanged(_ list: String) {
        orderSerial[list, default: 0] &+= 1
    }

    /// Each list's scroll view while it exists (the performance monitor finds the list by name).
    public var listView: [String: @MainActor () -> AnyObject?] = [:]

    /// Named counts the list rig logs once a second and resets (cells configured, heights
    /// measured, inbox builds and updates, list body passes): what each live tick costs.
    public private(set) var counts: [String: Int] = [:]
    /// Set by the rig: the counts are kept only while it measures.
    public var counting = false
    /// Set by the performance monitor: the counts are kept, and nothing else changes (`counting`
    /// also makes an apply lay out inside its own timing).
    public var tallying = false

    public func count(_ name: String, _ by: Int = 1) {
        guard counting || tallying else { return }
        counts[name, default: 0] += by
    }

    /// The counts so far, then zero.
    public func takeCounts() -> [String: Int] {
        defer { counts = [:] }
        return counts
    }

    /// Set by the rig: one slow apply's details (the list, its ms and what it did).
    public var onSlowApply: (@MainActor (_ line: String) -> Void)?

    // MARK: The volatility bench (verify/volatility/)

    /// Set by the volatility bench: each apply pass's main-thread time, in ms.
    public var onApplyTime: (@MainActor (_ list: String, _ ms: Double) -> Void)?

    /// Set by the stress watch (`ListReaderWatchProbe`): the main-thread ms of a named step of a list
    /// update (`ws.inbox`, `ws.model`, `ws.cell`), so a long frame says what it spent its time on.
    public var onPhase: (@MainActor (_ name: String, _ ms: Double) -> Void)?

    /// Runs `body`, and tells `onPhase` how long it took (nothing but the check when unset).
    public func phase<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        guard let onPhase else { return try body() }
        let started = DispatchTime.now().uptimeNanoseconds
        defer { onPhase(name, Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) }
        return try body()
    }
    /// Set by the volatility bench: a structure change (rows came, went or moved) the list showed,
    /// whether it animated, and whether rows came or went (`membership`) or only moved.
    public var onStructure: (@MainActor (_ list: String, _ animated: Bool, _ membership: Bool) -> Void)?
    /// While `onStructure` is called: the change is a move of the pages the list holds (rows far
    /// above or below the screen came or went). It applies with no animation by design, and the
    /// bench counts it apart: what it may not do is move a row on screen, which the motion audit judges.
    public var structureIsPageMove = false
    /// Set by the volatility bench: a reorder held back while the list moves (shown later, at rest).
    public var onHeld: (@MainActor (_ list: String) -> Void)?
    /// Set by the volatility bench: rows on screen redrawn in place with a new value, and whether
    /// the redraw ran inside a UIKit animation.
    public var onValues: (@MainActor (_ list: String, _ ids: [String], _ animated: Bool) -> Void)?
    /// Set by the volatility bench: a row that left the screen is drawn out by a copy of it (a fade
    /// or a slide), so its cell going is no vanish (`ListMotionAudit`).
    public var onLeaving: (@MainActor (_ list: String, _ id: String) -> Void)?
    /// Set by each list's structure apply: which way it applied (live with copies, or plain, and
    /// why), and the rows on screen that left it with no copy; the volatility bench names it in a
    /// vanish's note. Cleared by the bench each frame.
    public var applyPaths: [String: [String]] = [:]
    public func applyPath(_ list: String, _ path: String) {
        guard onLeaving != nil else { return }
        applyPaths[list, default: []].append(path)
    }

    /// One row cell on screen and the value it was last filled with (nil: none yet, a placeholder).
    public struct ShownRow {
        public var id: String
        public var value: AnyHashable?
        public init(id: String, value: AnyHashable?) {
            self.id = id
            self.value = value
        }
    }

    /// Set by each list that supports the volatility bench: the row cells on screen now, with
    /// the value each shows (the bench compares it with the store's).
    public var shownRows: [String: @MainActor () -> [ShownRow]] = [:]
}
#endif
