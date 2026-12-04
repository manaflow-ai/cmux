public import AppKit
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
/// - without Shift nothing changes: the hit test answers what it did, so a page and a terminal get the same drag
///   events as before. Releasing Shift over content the layout took gives the drag back (``linkDragGivesBack``).
///
/// AppKit finds a drag's destination by hit testing the window under the pointer, as for a click (classic's file drop
/// overlay rides the same hit test, `FileDropOverlayView.hitTest`), so the capture is a hit test answer, made only
/// while a link drag is live: a click, a text selection or a tab drag never sees it.
extension LayoutRootView {
    override public func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        if let event = NSApp.currentEvent, Self.pressTypes.contains(event.type) { linkWatch.pressed(event) }
        guard linkDropHandler != nil, found != nil, let url = linkWatch.liveLink() else { return found }
        return linkDragHit(url, at: convert(point, from: superview), found: found)
    }

    /// The hit test of a live link drag at `local` (this view's coordinates): the layout itself where Shift opens a
    /// target, else what the views below answered (`found`).
    func linkDragHit(_ url: URL, at local: CGPoint, found: NSView?) -> NSView? {
        let shift = linkWatch.shiftHeld
        let target = shift ? linkShiftTarget(url, at: local) : nil
        noteLinkDrag(url, at: local, shift: shift)
        guard target != nil else { return found }
        linkShift.captures += 1
        return self
    }

    /// The target a Shift drop of `url` at `local` opens, when it is the layout's: not a pane's middle, and one the
    /// App can open the link at.
    func linkShiftTarget(_ url: URL, at local: CGPoint) -> DropTarget? {
        guard let active = model.activeScreenID, let view = screenViews[active],
              let hit = view.dropTarget(at: view.convert(local, from: self), previous: tabDropHit) else { return nil }
        if case .pane(_, .center) = hit.target { return nil }
        guard linkDropHandler?(url, hit.target, false) == true else { return nil }
        return hit.target
    }

    /// Whether the drag at `windowPoint` reached the layout only through Shift, and Shift is up now: a view below
    /// (a page, a terminal) takes this drag's types there, so it goes back to it.
    func linkDragGivesBack(_ info: any NSDraggingInfo) -> Bool {
        guard !linkWatch.shiftHeld, let superview else { return false }
        let types = Set(info.draggingPasteboard.types ?? [])
        var view = super.hitTest(superview.convert(info.draggingLocation, from: nil))
        while let current = view, current !== self {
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
        armLinkHintDeadline()
        guard !shift, let pane = linkHintPane(at: local), linkHintTakes(url, pane: pane), let rect = frame(of: pane) else {
            linkHint.hide()
            return
        }
        linkHint.show(LayoutStrings.linkDragHoldShift, centeredIn: rect, within: bounds)
        installLinkHintMonitor()
    }

    /// The pane under `local`, nil over a column gap or a band.
    private func linkHintPane(at local: CGPoint) -> PaneID? {
        guard let active = model.activeScreenID, let view = screenViews[active],
              let hit = view.dropTarget(at: view.convert(local, from: self), previous: tabDropHit),
              case let .pane(pane, _) = hit.hit else { return nil }
        return pane
    }

    /// Whether the App opens `url` at an edge of `pane` (asked once per link).
    private func linkHintTakes(_ url: URL, pane: PaneID) -> Bool {
        if let answer = linkShift.answer, answer.url == url { return answer.takes }
        let takes = linkDropHandler?(url, .pane(pane, .right), false) == true
        linkShift.answer = (url, takes)
        return takes
    }

    /// How long the hint outlives the drag's last hit test here: AppKit hit-tests on every move and on its periodic
    /// updates while the pointer rests, so a pause keeps it; a drag that left the window lets it go.
    static let linkHintLinger: Duration = .milliseconds(1500)

    private func armLinkHintDeadline() {
        guard linkHint.isShowing, !linkShift.timer.isScheduled else { return }
        linkShift.timer.schedule(after: Self.linkHintLinger, reason: "link drag hint") { @MainActor [weak self] in
            guard let self else { return }
            let idle = CACurrentMediaTime() - self.linkShift.seen
            if idle >= 1.4 { self.endLinkDragHint() } else { self.armLinkHintDeadline() }
        }
    }

    private func installLinkHintMonitor() {
        guard linkShift.monitor == nil else { return }
        linkShift.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                                      .mouseMoved, .keyDown]) { [weak self] event in
            self?.endLinkDragHint()
            return event
        }
    }

    /// The drag ended (a drop, a cancel, the pointer left): the hint fades out.
    func endLinkDragHint() {
        linkHint.hide()
        linkShift.answer = nil
        linkShift.timer.cancel()
        if let monitor = linkShift.monitor {
            NSEvent.removeMonitor(monitor)
            linkShift.monitor = nil
        }
    }

    /// Hit-tested presses: a drag pasteboard written before one belongs to an earlier drag (``LinkDragWatch``).
    static let pressTypes: Set<NSEvent.EventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    /// Hit tests a Shift link drag took for the layout, cumulative.
    public var linkShiftCaptures: Int { linkShift.captures }

    /// `debug.drop_highlight` report's `link`: the hint and the Shift captures.
    public func linkDragReport() -> [String: Any] {
        ["hint_showing": linkHint.isShowing, "hint_text": linkHint.isShowing ? linkHint.text : "",
         "hint_frame": linkHint.isShowing ? NSStringFromRect(linkHint.frame) : "", "shift_captures": linkShift.captures,
         "pasteboard_reads": linkWatch.reads, "last_types": linkWatch.lastTypes, "highlight": dropHighlightShowing]
    }
}

/// A ``LayoutRootView``'s Shift link drag state: the hint's last sighting and its deadline, the monitor that hides it
/// at the first press, release, move or key after the drag (a drag session takes those itself), the App's answer for
/// the link, and the hit tests Shift took.
struct LinkShiftDragState {
    let timer: DemandTimer
    var seen: CFTimeInterval = 0
    var monitor: Any?
    var answer: (url: URL, takes: Bool)?
    var captures = 0
}
