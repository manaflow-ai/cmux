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
}
