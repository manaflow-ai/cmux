public import AppKit

/// A view in a pane whose pixels come from another thread or another process (a terminal's surface, a page), as a
/// layout commit reads it.
///
/// A layout change whose end is known when it starts (a split, a close, a zoom, an unzoom) shows in one commit: every
/// pane takes its new frame, and every pane's content its new size, in one presented frame. A view that draws in this
/// process lays out in that frame's pass and needs none of this. A producer on another thread or in another process
/// draws its new size some refreshes after it hears it, so the commit tells it the size ahead. One that reports at once
/// trails its pane (a Chromium page since 2026-11-28: no resize waits). One that reports later holds the commit at most
/// `ScreenContentView.commitBound` refreshes; still not ready then, it is late: its pane shows its own ground over its
/// content area, never the producer's old picture at the new size, until it reports.
///
/// The pane's layout asks the pane's content for its surfaces in the change's own turn
/// (`NSView.paneCommitSurfaces()`): the content's root view when it is one, else the surfaces the root names
/// (``PaneCommitSurfaceHosting``), else those of the top view of the root's content area (a browser's chrome, which
/// names its shown page). It walks no view tree, so a view none of them names takes no part.
///
/// A surface that hides or leaves its pane while it still owes a report will not draw for that pane, and need not
/// report: at each frame tick of the change, and when it shows, the layout takes the report of a surface the pane's
/// content no longer names as void (`ScreenContentView.owesReport`). So a pane shows its ground only for a surface its
/// content still names, until that surface reports or the pane's next commit finds it gone.
@MainActor
public protocol PaneCommitSurface: NSView {
    /// The next commit of this view's pane changes this view's size by `change` (points; negative: smaller). The pane
    /// chrome around the view keeps its size, so the view's size in that commit is its `bounds.size` plus `change`.
    /// The view draws for that size now and keeps showing what it shows.
    ///
    /// Called once per layout change, in the change's turn, on the main actor. A later call replaces an earlier one,
    /// and the earlier `ready` need not be called then.
    ///
    /// - Parameters:
    ///   - change: How much larger the view is in the commit.
    ///   - ready: Call it once, on the main actor: when a picture drawn for the new size shows in a commit made from
    ///     then on, or in this call (one already shows, or the surface trails its pane, as a Chromium page does).
    func commitWillResize(by change: CGSize, ready: @escaping @MainActor () -> Void)

    /// ``commitWillResize(by:ready:)`` for a change that takes a pane out (a close, or a pane moved off the screen):
    /// this view's pane grows into the place the pane that went leaves. A producer that shows a picture drawn ahead
    /// before its pane's commit shows (a Chromium page) draws nothing ahead for it: the pane that went still shows
    /// until that commit, so a picture at the grown size would show inside the old pane, cut at its edge, before the
    /// pane moves (U-39). It takes its size with its pane. By default the same as any other change.
    func commitWillResize(by change: CGSize, closing: Bool, ready: @escaping @MainActor () -> Void)

    /// A frame tick came while the pane's change still waits for this surface's report (at most
    /// `ScreenContentView.commitBound` of them per change). A surface that learns of its picture only by looking (a
    /// terminal: its renderer draws on its own thread) looks here and reports. `showsNow`: the change shows in this
    /// turn whatever the surface answers (its bound came, or its screen settles), and nothing asks again: such a
    /// surface reports now and trails its pane, or its pane shows its ground until a report that never comes. Nothing
    /// by default.
    func commitStillAwaited(showsNow: Bool)

    /// The change shows in this step: every pane of the screen has its new frame, in a commit that is still to come.
    /// A surface that keeps its last picture until it presents the next one itself (a terminal) presents here what
    /// it has drawn for its new size, so nothing runs between its pane's new frame and its picture.
    /// Called on the main actor for each surface of each pane the change resized or brought in, once the change's
    /// panes are placed.
    /// Nothing by default.
    func commitDidShow()

    /// Whether this surface has shown no picture yet and its first one is not drawn: a terminal made for a split's new
    /// pane, before its renderer's first frame. A change that brings its pane in waits for it with the change's other
    /// waits, inside the same `ScreenContentView.commitBound` frame ticks, so the new pane comes in with its picture
    /// and not on its ground alone. False once a picture shows or is drawn (a drawn one shows in the change's step,
    /// ``commitDidShow()``), and for a surface that draws none now. Read at each frame tick of the wait: O(1), no
    /// layout, no draw. False by default.
    var commitAwaitsFirstPicture: Bool { get }

    /// Whether this surface can keep its last drawn picture visible while a commit waits for its next size.
    /// Surfaces that return true may trail their pane until the next frame arrives instead of showing pane ground.
    var commitKeepsLastPicture: Bool { get }
}

public extension PaneCommitSurface {
    func commitWillResize(by change: CGSize, closing: Bool, ready: @escaping @MainActor () -> Void) {
        commitWillResize(by: change, ready: ready)
    }
    func commitStillAwaited(showsNow: Bool) {}
    func commitDidShow() {}
    var commitAwaitsFirstPicture: Bool { false }
    var commitKeepsLastPicture: Bool { false }
}

public extension NSView {
    /// The ``PaneCommitSurface``s of this view as the root of a pane's content: the view itself when it is one, else
    /// the ones it names (``PaneCommitSurfaceHosting``), else those of the top view that fills its content area
    /// (``paneCommitMotionTop``: the app's pane content puts a browser's chrome there), and none for any other view.
    /// A hidden view has none: it draws nothing and takes its size when it shows.
    ///
    /// No walk of the subtree: a layout change asks each resized pane once, in its own turn, and a pane with no
    /// surface costs a few casts and one look at its content area's views there.
    ///
    /// - Returns: The surfaces that take part in the pane's next commit.
    func paneCommitSurfaces() -> [any PaneCommitSurface] {
        guard !isHidden else { return [] }
        if let surface = self as? any PaneCommitSurface { return [surface] }
        if let hosting = self as? any PaneCommitSurfaceHosting { return hosting.commitSurfaces }
        guard let top = paneCommitMotionTop, top !== self else { return [] }
        if let surface = top as? any PaneCommitSurface { return [surface] }
        return (top as? any PaneCommitSurfaceHosting)?.commitSurfaces ?? []
    }

    /// The ``PaneCommitSurface``s of this view as the root of the content of a pane that a layout change brings in (a
    /// split's new pane): the view itself when it is one, else each shown view of its content area that is one. It
    /// reads no geometry, unlike ``paneCommitSurfaces()``: such a pane has no size until its change shows, and an area
    /// with no size has no view that fills it. A hidden view has none. O(the area's views), no layout.
    ///
    /// - Returns: The surfaces whose first picture the change waits for and shows.
    func paneIncomingSurfaces() -> [any PaneCommitSurface] {
        guard !isHidden else { return [] }
        if let surface = self as? any PaneCommitSurface { return [surface] }
        return paneCommitMotionArea?.subviews.compactMap { $0.isHidden ? nil : $0 as? any PaneCommitSurface } ?? []
    }

    /// Whether this view, as the root of the content of a pane that a layout change brings in, still waits for its
    /// first picture: the content its area waits for is not made yet (``PaneContentAreaView/waitingGround``: a split's
    /// stand-in terminal, made after its key's frame), or one of its surfaces has drawn none
    /// (``PaneCommitSurface/commitAwaitsFirstPicture``). A hidden view waits for none. O(the area's views), no layout.
    var paneAwaitsFirstPicture: Bool {
        guard !isHidden else { return false }
        if paneCommitMotionArea?.waitingGround != nil { return true }
        return paneIncomingSurfaces().contains { $0.commitAwaitsFirstPicture }
    }
}
