import AppKit
import CmuxNextWakeups
import QuartzCore

/// What the list keeps between the two calls AppKit makes for one clip move, so a scroll tick does its work once.
struct SidebarScrollTick {
    /// The clip's bounds `prepareContent(in:)` last realized rows for, until the clip's next bounds notification reads
    /// it (`clipMoved`): AppKit asks for a move's content before it posts the move.
    var clipRealizedByPrepare: NSRect?
    /// Where on screen the pointer was at the last pointer event the list sent on to the hover cards; nil once the
    /// pointer left the list.
    var pointerSent: CGPoint?
    /// Sends a still pointer on to the hover cards once the rows under it rest (`pointerEvent`).
    let pointerRest = DemandTimer(owner: "SidebarListView.pointerRest")
    /// The list's one tracking area (`keepHoverArea`).
    var hoverArea: NSTrackingArea?
    /// How many reads of the held drag run now (`updateDrag`, the edge autoscroll's tick): a move of the clip inside
    /// one is that read's own doing, and is not read again (`dragFollowsScroll`).
    var dragReads = 0
}

// One scroll tick: AppKit's ask for the move's content, then the clip's bounds notification.
extension SidebarListViewComponents {
    /// Responsive scrolling (`SidebarScrollView`) asks for content past the visible rows before it scrolls there off
    /// the main thread. The list prepares exactly the rows it realizes, and says so (`realizeVisibleRows` keeps
    /// `preparedContentRect` the realization rect), so AppKit never counts a row as drawn that has no view.
    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: realizationRect())
        guard !isShiftingViewport else { return }
        realizeVisibleRows()
        // AppKit asks from inside the clip's bounds change, before that change's notification is posted: the
        // notification (`clipMoved`) then finds this move's rows realized.
        scrollTick.clipRealizedByPrepare = enclosingScrollView?.contentView.bounds
    }

    /// The clip moved (its bounds notification, `SidebarView`): the rows now in range get views. One realize per move:
    /// when AppKit already asked for this move's content (`prepareContent(in:)`, inside the same bounds change, ahead
    /// of the notification) the rows are realized, and a second pass would only prune, follow the stuck header and
    /// hit-test the hover again for the same clip (62 of 185 realize samples while scrolling 1,450 workspaces,
    /// sample-scroll 2026-12-07).
    func clipMoved() {
        defer { dragFollowsScroll() } // a held drag is read where the pointer is over the rows now
        let prepared = scrollTick.clipRealizedByPrepare
        scrollTick.clipRealizedByPrepare = nil
        if let prepared, prepared == enclosingScrollView?.contentView.bounds { return }
        realizeVisibleRows()
    }

    // MARK: - A held drag while the list scrolls

    /// The clip moved under a held drag with no move of the pointer (a wheel, a trackpad, a key). The card is a view
    /// of the scrolled list and the gap is among its rows, so both went with the content, away from the pointer,
    /// until the pointer's next move: the card trailed the hand and the gap stood rows from it. The drag is read
    /// again where the pointer is, in the turn of the clip's move, as the edge autoscroll's tick reads it after its
    /// own scroll. Not before the drag's first read (a lift has no pointer yet), and not while the list is at work on
    /// its rows (a read of the drag, a pass over the rows, a reload under the drag, its own shift of the viewport):
    /// each of those moves the clip itself and reads the drag where it needs it.
    func dragFollowsScroll() {
        guard let drag, drag.readRevision != nil, scrollTick.dragReads == 0, passRowGeometry == nil, !springsRows,
              !isShiftingViewport else { return }
        updateDrag(windowPoint: drag.lastWindowPoint)
    }

    /// A read of the held drag begins (`updateDrag`): the time it began at, for `dragReadEnded(since:)`.
    func dragReadBegins() -> CFTimeInterval {
        scrollTick.dragReads += 1
        return CACurrentMediaTime()
    }

    /// The read of the held drag that began at `started` ended: its main-thread time is the last drag move's.
    func dragReadEnded(since started: CFTimeInterval) {
        scrollTick.dragReads -= 1
        lastDragWorkMs = (CACurrentMediaTime() - started) * 1000
    }

    // MARK: - A leaving row's view goes straight to an entering row

    /// The view a scroll gives row `key`, which has none. A workspace row takes the view of a workspace row this move
    /// pushed out of the keep rect, shown as it is: the leaving row gives its view up and the entering one is set in
    /// it, with no park between. Parking hides the view and taking a parked one shows it, and each flip of `isHidden`
    /// walks the row's whole subtree twice in AppKit, stops and restarts its spinner and reads every hover button's
    /// icon side again: 98 of 185 realize samples while scrolling 1,450 workspaces (sample-scroll 2026-12-07), more
    /// than setting the rows' content (46). A steady scroll frees a row for each one it brings in, so it flips none.
    ///
    /// The row's own parked view still wins (a scroll that turns back shows it with its content), and with no leaving
    /// row the pool serves as before (`dequeue`). Not during a drag or a drop: their rows are lifted, suppressed or
    /// springing, and the pool's path already handles each of those.
    func scrollView(for key: SidebarRowKey, leavers: inout [WorkspaceRowView]?) -> SidebarRowView {
        guard case .workspace = key, !rowPool.parks(key), drag == nil, settling == nil, landing == nil, external == nil else {
            return dequeue(key, rebinding: true)
        }
        if leavers == nil { leavers = scrollLeavers() }
        guard let view = leavers?.popLast() else { return dequeue(key, rebinding: true) }
        rowViews[view.key] = nil
        release(view)
        view.prepareForReuse(key: key)
        if view.isHidden { view.isHidden = false } // a row a lift had suppressed
        wire(view, key: key)
        return view
    }

    /// The realized workspace rows a scroll to the clip's bounds now pushes out of the keep rect, in this list: the
    /// views `pruneOffscreen` would park at the end of this pass.
    private func scrollLeavers() -> [WorkspaceRowView] {
        let keepRect = realizationRect().insetBy(dx: 0, dy: -SidebarStyle.pruneMargin)
        return rowViews.compactMap { key, view in
            guard let view = view as? WorkspaceRowView, view.superview === self, leaves(key, keepRect) else { return nil }
            return view
        }
    }

    // MARK: - A still pointer while the rows move

    /// A mouse moved or entered event from the list's tracking area. One at a new place is the pointer's own move:
    /// the hover and the hover cards follow it at once. One at the place of the last event is the rows moving under a
    /// still pointer (a scroll: AppKit sends them as the content passes), so the hover pill follows from the list's
    /// own geometry, as a realize's does, and the hover cards hear where the pointer is once, when the rows rest
    /// (`scrollHoverSettle`, as the hovered row is forwarded). Sent on every tick, each event had the hover cards ask
    /// the window server which window is on top there, a round trip the main thread waits on: 114 samples, 83 of them
    /// blocked, of 1,847 while scrolling 1,450 workspaces (sample-scroll 2026-12-07). A scroll dismisses a pending or
    /// shown card on its next wheel event anyway, so the card of the row the pointer rests on is the one that shows.
    func pointerEvent(_ event: NSEvent) {
        if groupNameClick.isWaiting, event.type == .mouseMoved {
            groupNameClick.pointerMoved(to: convert(event.locationInWindow, from: nil), now: event.timestamp)
        }
        guard let window else { return updateHover(event.locationInWindow) }
        let screen = window.convertPoint(toScreen: event.locationInWindow)
        guard screen == scrollTick.pointerSent else {
            scrollTick.pointerSent = screen
            scrollTick.pointerRest.cancel()
            return updateHover(event.locationInWindow)
        }
        let followed = hoverFollowsScroll
        hoverFollowsScroll = true
        defer { hoverFollowsScroll = followed }
        updateHover()
        scrollTick.pointerRest.schedule(after: scrollHoverSettle) { @MainActor [weak self] in
            guard let self, let window = self.window, self.scrollTick.pointerSent == screen else { return }
            self.updateHover(window.convertPoint(fromScreen: screen))
        }
    }

    /// The pointer left the list: its next event, wherever it is, is a move.
    func forgetStillPointer() {
        scrollTick.pointerSent = nil
        scrollTick.pointerRest.cancel()
    }

    // MARK: - The list's tracking area

    /// The list's one tracking area, made once: `.inVisibleRect` follows the clip, so it never needs replacing. AppKit
    /// calls `updateTrackingAreas` on every scroll tick (the clip's move dirties every view under it), and making the
    /// area again each time had AppKit send its entered event again under a still pointer, the hover path above. Any
    /// other area on the list goes, as before.
    func keepHoverArea() {
        var kept = false
        for area in trackingAreas {
            if area === scrollTick.hoverArea { kept = true } else { removeTrackingArea(area) }
        }
        guard !kept else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        scrollTick.hoverArea = area
    }
}
