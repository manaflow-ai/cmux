import AppKit
import CmuxNextDesign

/// A layout change that shows in one commit (a split, a close, a zoom, an unzoom) tells the shown Chromium page its new
/// size in the change's own turn, so Chromium lays out at the zoomed size as early as it can (Lawrence 2026-11-20, the
/// AWS console: two to four white frames and a relayout in each zoom). The page is ready in that same turn, so the
/// change shows in the next display frame: no commit waits for a page, and a page that lays out late trails its pane
/// (the user's rule, 2026-11-28: "resizing windows or panes should never be blocked by waiting for something for any
/// reason").
///
/// - With a resize fence (`CMUX_CEF_RESIZE_FENCE=1`, a measured arm: ``CEFLayerHosting/joinsResizeFence``) the page
///   takes the size only in the pass that shows the change, and that resize joins the window's fence
///   (``CEFLayerHosting/paneCommitWillResize(_:)``): the render server holds the commit for the page's first frame.
/// - Without one (the default), a page whose pane gets larger by more than a point (see below) takes the size now,
///   ahead of the commit, the way the change's terminals draw ahead: it holds that size at the top-left corner of this
///   view, which clips it to the pane's old size (``holdPageAtRest(_:)``). The commit then gives this view the size the
///   page already has, and the hold ends. Until the page's frame at that size comes, its old frame shows at its
///   top-left corner beside its backdrop; when it laid out is noted (``CEFCommitPageWait``).
///
/// A pane that gets smaller keeps its own picture through its motion and takes its size at the end
/// (`PaneCommitMotionPicture`), so nothing is drawn ahead for it. Only the fence's path makes main wait for a page.
///
/// A close (or a pane moved off the screen) draws nothing ahead either (U-39): the pane that goes still shows until the
/// commit, so the page's frame at its grown size, which Chromium shows whenever it comes (no fence), showed inside the old
/// pane, cut at its edge, with the pane that goes still beside it (a split's top pane closing: the bottom page laid out for
/// the whole height, its composer below the window). The page takes its size with its pane, in the pass that shows the
/// close, and trails it there as any page that lays out late (the user's rule, 2026-11-28).
///
/// A pane that gets at most ``commitAheadLeastGrowth`` larger on each side (a swap or a move between the halves of an
/// odd width: 683 and 684 points) draws nothing ahead either: its old picture covers the new area but for that one
/// point, beside the page's own backdrop, as a pane that gets one point smaller cuts one point off it. Drawn ahead, the
/// page showed its layout at the new size in place, cut to the old pane, for two to three frames before the panes
/// swapped, and its wait (since removed) put the swap itself those frames late (cmuxterm-hq#19032 cause 2,
/// half-browser swap: 6 movers after the commit, 2 to 3 partial frames, about 28 ms, fleet job 9c35cd0a).
extension CEFTabContentView: PaneCommitSurface {
    /// A painted Chromium page can continue showing its last compositor frame while its next-size frame arrives.
    /// Keeping that picture avoids the pane's late ground hiding a chat that already moved into place.
    var commitKeepsLastPicture: Bool { tab?.documentPainted == true }

    /// The most a pane may grow on each side and still show its page's old picture in the commit, in points.
    static let commitAheadLeastGrowth: CGFloat = 1

    /// Whether a commit that changes this view's size by `change` gives the page its new size ahead of it: the pane
    /// gets larger on a side by more than ``commitAheadLeastGrowth``, and smaller on neither.
    static func drawsAhead(for change: CGSize) -> Bool {
        change.width >= 0 && change.height >= 0
            && (change.width > commitAheadLeastGrowth || change.height > commitAheadLeastGrowth)
    }

    func commitWillResize(by change: CGSize, ready: @escaping @MainActor () -> Void) {
        commitWillResize(by: change, closing: false, ready: ready)
    }

    func commitWillResize(by change: CGSize, closing: Bool, ready: @escaping @MainActor () -> Void) {
        // A later change replaces an earlier one, whose report is void.
        commitWait?.cancel()
        commitWait = nil
        guard window != nil, let tab, tab.host.hostView.superview === self else {
            endCommitAhead()
            return ready()
        }
        let hosting = tab.host.hostView.layerHosting
        // Only a page that can join the fence owes its resize to it; any other draws ahead below.
        hosting.paneCommitWillResize(change != .zero && hosting.joinsResizeFence)
        let size = CGSize(width: bounds.width + change.width, height: bounds.height + change.height)
        guard !hosting.joinsResizeFence, !closing, Self.drawsAhead(for: change),
              let scale = window?.backingScaleFactor, scale > 0,
              // Another hold (a drag's, a key resize's, a spring's rest) keeps the size it holds.
              heldPageSize == nil || commitAheadSize != nil, pageMotionHold == nil, !pageRestHold,
              holdPageAtRest(size) else {
            endCommitAhead()
            return ready()
        }
        commitAheadSize = size
        // The page window takes the size in this turn, so Chromium lays out while the old layout shows.
        layoutContent()
        commitWait = CEFCommitPageWait(tab: tab, view: self, pixels: CGSize(width: size.width * scale, height: size.height * scale),
                                       using: tab.host.commitLayoutWait) { [weak self] in self?.endCommitAhead() }
        ready()
    }

    /// The page lets the size it took ahead go and lays out at this view's size: the commit showed (this view took its
    /// new size), the change went, or the commit never showed (``CEFCommitPageWait/releaseFrames``). The page's layout
    /// is still noted.
    func endCommitAhead() {
        guard commitAheadSize != nil else { return }
        commitAheadSize = nil
        commitWait?.holdEnded()
        dropHold()
        layoutContent()
    }

    /// The page hides or leaves its pane while it took a size ahead: it draws nothing more for that commit, so its
    /// layout is noted now and it lets the size go.
    func leaveCommitAhead() {
        let wait = commitWait
        commitWait = nil
        endCommitAhead()
        wait?.report()
    }
}
