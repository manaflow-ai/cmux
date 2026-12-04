public import AppKit
import CmuxNextWakeups
import QuartzCore

/// Shift-drag a link into a split (Lawrence 2026-12-03: "if i drag a chrome link, i want to be able to hold shift to
/// then open it as a split. and show a liquid glass toast ... idk if this will interfere with any websites tho?").
///
/// A native drag of a link (``LinkDragWatch``: a page's anchor, a bookmark, the site chip, a URL from another app, a
/// selection that is one web address) that crosses the layout:
/// - shows the hint "Hold Shift to open as split" on the pane under the pointer, while Shift is up;
/// - with Shift held, the layout takes the drag where it shows a target that is not a pane's middle: a pane's edge
///   (a split there), a column gap or the window's edge (a new column), an edge band (a dock). The tab bar was the
///   layout's already (a new tab). The middle of a pane stays its content's: a page's own drop zones keep their drops.
/// - without Shift nothing changes: the catcher over the panes (``LinkDragCatcherView``) answers no hit test, so a
///   page and a terminal get the same drag events as before. Releasing Shift over content the layout took gives the
///   drag back (``linkDragGivesBack``).
///
/// AppKit asks the views registered for a drag's types for their hit test; the catcher is one, on top of the panes,
/// and answers only while a link drag is live (a click, a text selection or a tab drag never sees it).
extension LayoutRootView {
    /// The catcher's hit test (``LinkDragCatcherView``) at `local` (this view's coordinates): whether a live link drag
    /// is here with Shift held where the layout opens a target. It shows, moves or hides the hint as it goes.
    /// `link`: the drag's own link, when a drag call asks (``LinkDragCatcherView``); a hit test reads the live drag.
    func linkShiftTakes(at local: CGPoint, link: URL? = nil) -> Bool {
        guard linkDropHandler != nil, let url = link ?? linkWatch.liveLink() else { return false }
        let shift = linkWatch.shiftHeld
        let target = shift ? linkShiftTarget(url, at: local) : nil
        linkShift.last = "shift=\(shift) target=\(target.map { String(describing: $0) } ?? "none") pane=\(linkHintPane(at: local)?.rawValue ?? "none")"
        linkShift.hits += 1
        noteLinkDrag(url, at: local, shift: shift)
        guard target != nil else { return false }
        linkShift.captures += 1
        return true
    }

    /// The target a Shift drop of `url` at `local` opens, when it is the layout's: not a pane's middle, and one the
    /// App can open the link at.
    func linkShiftTarget(_ url: URL, at local: CGPoint) -> DropTarget? {
        guard let active = model.activeScreenID, let view = screenViews[active],
              let hit = view.dropTarget(at: view.convert(local, from: self), previous: tabDropHit) else { return nil }
        if case .pane(_, .center) = hit.target { return nil }
        guard linkTakes(url, at: hit.target) else { return nil }
        return hit.target
    }

    /// Whether the drag at `windowPoint` reached the layout only through Shift, and Shift is up now: a view below
    /// (a page, a terminal) takes this drag's types there, so it goes back to it.
    func linkDragGivesBack(_ info: any NSDraggingInfo) -> Bool {
        guard !linkWatch.shiftHeld, let superview else { return false }
        let types = Set(info.draggingPasteboard.types ?? [])
        var view = hitTest(superview.convert(info.draggingLocation, from: nil))
        while let current = view, current !== self, current !== linkShift.catcher {
            if !Set(current.registeredDraggedTypes).isDisjoint(with: types) { return true }
            view = current.superview
        }
        return false
    }

    // MARK: The hint

    /// Shows, moves or hides the hint for a link drag at `local`, and re-arms the deadline that hides it once the
    /// drag stops reaching this layout.
    func noteLinkDrag(_ url: URL, at local: CGPoint, shift: Bool) {
        linkShift.seen = CACurrentMediaTime()
        defer { armLinkHintDeadline() }
        guard !shift else { return hideLinkHint("shift") }
        // Over a column gap or the window's edge no pane is under the pointer: the hint stays where it is (a Shift
        // drop there opens a new column), or shows over the whole layout when the drag came in there.
        guard let pane = linkHintPane(at: local) else {
            if !linkHint.isShowing { linkHint.show(LayoutStrings.linkDragHoldShift, centeredIn: bounds, within: bounds) }
            return
        }
        guard linkTakes(url, at: .pane(pane, .right)), let rect = frame(of: pane) else { return hideLinkHint("refused") }
        linkHint.show(LayoutStrings.linkDragHoldShift, centeredIn: rect, within: bounds)
    }

    private func hideLinkHint(_ why: String) {
        if linkHint.isShowing { linkShift.hides[why, default: 0] += 1 }
        linkHint.hide()
    }

    /// The pane under `local`, nil over a column gap or a band.
    private func linkHintPane(at local: CGPoint) -> PaneID? {
        guard let active = model.activeScreenID, let view = screenViews[active],
              let hit = view.dropTarget(at: view.convert(local, from: self), previous: tabDropHit),
              case let .pane(pane, _) = hit.hit else { return nil }
        return pane
    }

    /// Whether the App opens `url` at `target`, asked once per link and target (hit tests run on every move).
    private func linkTakes(_ url: URL, at target: DropTarget) -> Bool {
        if linkShift.url != url { linkShift.url = url; linkShift.takes = [:] }
        if let answer = linkShift.takes[target] { return answer }
        let answer = linkDropHandler?(url, target, false) == true
        linkShift.takes[target] = answer
        return answer
    }

    /// How long the hint outlives the drag's last hit test here: AppKit hit-tests on every move and on its periodic
    /// updates while the pointer rests, so a pause keeps it; a drag that left the window lets it go.
    static let linkHintLinger: Duration = .milliseconds(1500)

    private func armLinkHintDeadline() {
        guard linkHint.isShowing, !linkShift.timer.isScheduled else { return }
        linkShift.timer.schedule(after: Self.linkHintLinger, reason: "link drag hint") { @MainActor [weak self] in
            guard let self else { return }
            let idle = CACurrentMediaTime() - self.linkShift.seen
            if idle >= 1.4 { self.endLinkDragHint("deadline") } else { self.armLinkHintDeadline() }
        }
    }

    /// The layout's event monitor (``handleMonitored(_:)``): a press anywhere in the App starts a new baseline for the
    /// drag pasteboard, and the first press, move or key after a drag hides the hint (a drag session takes those).
    func noteMonitoredForLinkDrag(_ event: NSEvent) {
        if Self.pressTypes.contains(event.type) { linkWatch.pressed(event) }
        if linkHint.isShowing, [.leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .keyDown].contains(event.type) {
            endLinkDragHint("event \(event.type.rawValue)")
        }
    }

    /// The drag ended (a drop, a cancel, the pointer left): the hint fades out.
    func endLinkDragHint(_ why: String = "drag ended") {
        if linkHint.isShowing { linkShift.hides[why, default: 0] += 1 }
        linkHint.hide()
        linkShift.url = nil
        linkShift.takes = [:]
        linkShift.timer.cancel()
    }

    /// Presses: a drag pasteboard written before one belongs to an earlier drag (``LinkDragWatch``).
    static let pressTypes: Set<NSEvent.EventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    /// Hit tests a Shift link drag took for the layout, cumulative.
    public var linkShiftCaptures: Int { linkShift.captures }

    /// `debug.drop_highlight` report's `link`: the hint and the Shift captures.
    public func linkDragReport() -> [String: Any] {
        ["hint_showing": linkHint.isShowing, "hint_text": linkHint.isShowing ? linkHint.text : "",
         "hint_frame": linkHint.isShowing ? NSStringFromRect(linkHint.frame) : "", "shift_captures": linkShift.captures,
         "pasteboard_reads": linkWatch.reads, "last_types": linkWatch.lastTypes, "highlight": dropHighlightShowing,
         "link_hits": linkShift.hits, "last_hit": linkShift.last, "hint_hides": linkShift.hides, "no_button": linkWatch.noButton,
         "no_drag": linkWatch.noDrag, "idle_events": linkWatch.idleEvents, "drag_calls": linkShift.dragCalls, "answers": linkShift.takes.map { "\($0.key)=\($0.value)" }]
    }
}

/// A ``LayoutRootView``'s Shift link drag state: the hint's last sighting and its deadline, the App's answers for the
/// dragged link by target, and the hit tests Shift took.
struct LinkShiftDragState {
    let timer: DemandTimer
    /// Over the panes, the view that takes a Shift link drag (``LinkDragCatcherView``).
    let catcher = LinkDragCatcherView()
    var seen: CFTimeInterval = 0
    var url: URL?
    var takes: [DropTarget: Bool] = [:]
    var captures = 0
    /// What the `debug.drop_highlight` report shows of the last drags: link hit tests, the last one, hint hides by why.
    var hits = 0
    var last = ""
    var hides: [String: Int] = [:]
    var dragCalls = 0
}
