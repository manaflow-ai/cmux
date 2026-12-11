import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages

extension PanePaintHold {
    /// ``firstDrawLimit`` in the app: as long as a page in sight stays for the one that replaces it
    /// (``AgentPaneDrawFirst/bound``). A test process keeps ``limit`` (nil) unless a test sets the limit itself: its
    /// pages never paint, and every switch in every suite would wait this long.
    static let firstDrawDefault: Duration? = TestProcess.isCurrent ? nil : AgentPaneDrawFirst.bound

    /// Whether what `view` waits for has drawn nothing yet: a pane in its shown part has no view for its selected tab
    /// (``UnshownPanes``), or a page there never painted and has no picture of itself to show
    /// (``PaneFirstPaintGated/standInUntilPainted()``). Shown as it is, such a view is an empty pane under its tab row,
    /// or a page's loading cover. One that only waits to draw again at a new size shows its last frame: false.
    static func drewNothing(_ view: NSView) -> Bool {
        guard UnshownPanes(in: view).panes.isEmpty else { return true }
        return UnpaintedPages(in: view).pages.contains { !$0.standInUntilPainted() }
    }

    /// Lays the cover over `incoming` when it has drawn nothing and this hold waits past ``limit`` for it; says whether it
    /// lies. A close's swap asks at once (``begin(outgoing:incoming:in:keepingPlaceIn:endsAtLimit:release:ended:)``): it
    /// keeps the closed workspace, whose closed tab's content leaves a few frames on, and bare ground showed until ``limit``.
    @discardableResult func covers(_ incoming: NSView) -> Bool {
        guard frames != nil, let host = incoming.superview, let bound = firstDrawLimit, bound > Self.limit,
              Self.drewNothing(incoming) else { return false }
        if endsAtLimit, let kept { PaintHoldKeptPages.still(kept, until: self) } // a closed chat over the cover takes no click
        if waitCover == nil { waitCover = PaintHoldWaitCover.lay(over: incoming, in: host) }
        return true
    }

    /// The pages in `view` that never painted draw out of sight for the hold under way (``drawUnseen(_:)``). One that
    /// lay in place when its hold began is hidden to its engine under the clear view and draws no frame there, so a
    /// hold that waits for that frame past ``limit`` could only end at its last limit.
    func drawUnpaintedUnseen(in view: NSView) {
        for page in UnpaintedPages(in: view).pages { if let page = page as? any PanePaintHoldUnseen { drawUnseen(page) } }
        PageWebView.syncChromiumVisibility(in: view)
    }
}

/// What lies over the content while a hold keeps the view before on screen past its usual limit
/// (``PanePaintHold/firstDrawLimit``).
///
/// It shows the shared loading mark in the middle, the mark a chat's loading cover draws: what shows under it is the
/// view before, and with no mark that read as a window that had not taken the click. And it takes the pointer: a
/// click on what shows would land on the unseen view above it (a tab of a workspace not on screen yet). Keys are not
/// its concern: they go to the incoming view, as in any hold.
final class PaintHoldWaitCover: NSView {
    let mark = StatusIndicatorView.spinner()

    /// Laid over `view` in `host`, at its frame.
    static func lay(over view: NSView, in host: NSView) -> PaintHoldWaitCover {
        let cover = PaintHoldWaitCover(frame: view.frame)
        cover.autoresizingMask = [.width, .height]
        cover.mark.spin(true)
        cover.addSubview(cover.mark)
        host.addSubview(cover, positioned: .above, relativeTo: view)
        return cover
    }

    override func layout() {
        super.layout()
        let side = AgentPaneLoadingView.markSide
        mark.frame = NSRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }

    /// The whole of it takes the pointer, its mark too.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}
