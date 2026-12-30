import AppKit
import CmuxNextDesign
import CmuxNextWakeups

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
    /// True while a scroll moved rows under a still pointer and `scrollHoverSettle` has not yet rested:
    /// hover action buttons (close, more, pin, trailing fade masks) defer until scroll rests or pointer moves.
    var hoverControlsSuppressed = false
    struct TitleInkKey: Equatable {
        let archived: Bool
        let isDark: Bool
        let windowBackground: ThemeRGB
        let textPrimary: ThemeRGB
        let selectionFill: ThemeRGB
        let pressedFill: ThemeRGB
        let backgroundOpacity: Double
        let titleOpacity: Double
    }
    var cachedTitleInk: (key: TitleInkKey, color: NSColor)?
}

/// Leaving row views freed by the current scroll tick, handed straight to entering rows of the same kind
/// without flipping `isHidden`.
struct SidebarScrollLeavers {
    var workspaces: [WorkspaceRowView] = []
    var groups: [GroupHeaderRowView] = []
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
        let prepared = scrollTick.clipRealizedByPrepare
        scrollTick.clipRealizedByPrepare = nil
        if let prepared, prepared == enclosingScrollView?.contentView.bounds { return }
        realizeVisibleRows()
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
    func scrollView(for key: SidebarRowKey, leavers: inout SidebarScrollLeavers?, keepingStuck: SidebarRowKey?? = nil) -> SidebarRowView {
        let supportsHandover: Bool = switch key {
        case .workspace, .group: true
        default: false
        }
        guard supportsHandover, !rowPool.parks(key), drag == nil, settling == nil, landing == nil, external == nil else {
            return dequeue(key, rebinding: true)
        }
        if leavers == nil { leavers = scrollLeavers(keepingStuck: keepingStuck) }
        let reused: SidebarRowView? = switch key {
        case .workspace: leavers?.workspaces.popLast()
        case .group: leavers?.groups.popLast()
        default: nil
        }
        guard let view = reused else { return dequeue(key, rebinding: true) }
        rowViews[view.key] = nil
        release(view)
        view.prepareForReuse(key: key)
        if view.isHidden { view.isHidden = false } // a row a lift had suppressed
        wire(view, key: key)
        return view
    }

    /// The realized workspace and group header rows a scroll to the clip's bounds now pushes out of the keep rect,
    /// in this list: the views `pruneOffscreen` would park at the end of this pass.
    private func scrollLeavers(keepingStuck: SidebarRowKey?? = nil) -> SidebarScrollLeavers {
        let keepRect = realizationRect().insetBy(dx: 0, dy: -SidebarStyle.pruneMargin)
        var result = SidebarScrollLeavers()
        for (key, view) in rowViews where view.superview === self && leaves(key, keepRect, keepingStuck: keepingStuck) {
            if let ws = view as? WorkspaceRowView { result.workspaces.append(ws) }
            else if let group = view as? GroupHeaderRowView { result.groups.append(group) }
        }
        return result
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
    /// Cached `SidebarStyle.nameInk(.title, archived:)` for this list instance: avoids re-running
    /// `ThemeTokens.sidebarTitle`s WCAG contrast search on every scrolled rows `updateLayer()`.
    func cachedRowTitleInk(archived: Bool) -> NSColor {
        let tokens = themeTokens
        let key = SidebarScrollTick.TitleInkKey(
            archived: archived, isDark: tokens.isDark, windowBackground: tokens.windowBackground,
            textPrimary: tokens.textPrimary, selectionFill: tokens.selectionFill,
            pressedFill: tokens.pressedFill, backgroundOpacity: tokens.backgroundOpacity,
            titleOpacity: SidebarRowTuning.titleOpacity.value
        )
        if let cached = scrollTick.cachedTitleInk, cached.key == key { return cached.color }
        let color = SidebarStyle.nameInk(.title, archived: archived)
        scrollTick.cachedTitleInk = (key, color)
        return color
    }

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
