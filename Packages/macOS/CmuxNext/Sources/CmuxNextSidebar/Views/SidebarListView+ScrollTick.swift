import AppKit

/// What the list keeps between the two calls AppKit makes for one clip move, so a scroll tick does its work once.
struct SidebarScrollTick {
    /// The clip's bounds `prepareContent(in:)` last realized rows for, until the clip's next bounds notification reads
    /// it (`clipMoved`): AppKit asks for a move's content before it posts the move.
    var clipRealizedByPrepare: NSRect?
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
}
