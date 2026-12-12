import AppKit
import CmuxNextDesign
import CmuxNextTerminalGeometry
import GhosttyNextKit

/// A terminal's size request while its window's commit owns its frame (``TerminalSurfaceView/place(_:anchor:)``).
struct TerminalFrameOwnership {
    /// Ghostty leaves new host sizes to cmux (`ghostty_surface_set_host_present` EMBEDDER): set when the surface is
    /// made, for its whole life (cmux-ad m19: the window's commit owns every terminal frame; no switch).
    var embedderPresents = false
    /// The frame the host wants now.
    var wanted: CGRect?
    /// The wanted size is a key press's: its host drew it ahead for the press (``TerminalHostView`` `aheadOfKeyResize`)
    /// when its placement asked it. A press whose snap shows while the last press's frame is not drawn yet keeps its
    /// grid when that frame lands (review of f7d99d41: it went with the host's mark). It stays after the landing, so it
    /// counts only for a size asked and not shown (``followsKeyResize(hostMark:)``).
    var keyResize = false
    /// The edge a kept frame rides while the host's area moves.
    var anchor: PaneMotionAnchor = .top
    /// The size asked of Ghostty and not shown yet (one at a time).
    var inFlight: CGSize?
    /// A key resize drives the size: the host's mark with a size drawn ahead or asked, or a key press's wanted size
    /// asked and not shown. Not a mark left from a landed key resize: a split's, close's or zoom's size drawn ahead is
    /// render only, its grid at its landing (review of 0851aa7d, finding 1; m58, review of #38125 finding 1).
    func followsKeyResize(hostMark: Bool) -> Bool {
        (hostMark && (ahead != nil || inFlight != nil)) || (keyResize && inFlight != nil)
    }
    /// The view takes the size Ghostty already has: no new size goes to Ghostty, and the cursor box follows after the
    /// Core Animation lock (``TerminalSurfaceView/frameDidLand()``).
    var landing = false
    /// The display scale the layer takes with the frame drawn at it (its window moved to a display of another scale,
    /// ``TerminalSurfaceView/holdsScale(_:)``); until then the layer keeps the scale of the frame it shows.
    var scale: CGFloat?
    /// Draw ahead (cmux-ad m18 and m26): the size its pane's spring gives it at the next refresh, asked of Ghostty after
    /// this refresh's commit with its grid to the PTY (RESIZE P0 11), so the renderer and the program draw it during the
    /// refresh and the next pass presents it with its bounds. Nil when nothing is drawn ahead.
    var ahead: CGSize?
    /// The draw-ahead size the presenter gives Ghostty after this turn's pass (``TerminalFramePresenter/drawAhead(_:)``).
    var pendingAhead: CGSize?
    /// Monotonic counter bumped whenever `ghostty_surface_set_size` sends new pixel dimensions.
    var resizeGeneration: UInt64 = 0
    /// What waits for the frame drawn at the size a reveal gave it (``TerminalSurfaceView/whenRedrawn(_:)``).
    var revealWaiters: [() -> Void] = []
    /// A reveal waits for this terminal's first frame (``TerminalFirstFrame``): what waits in ``revealWaiters`` goes on
    /// once a frame of it shows.
    var firstFrameWaits = false
    /// The commit that showed a frame of this terminal was reported (``TerminalSurfaceView/hostFrameCommitted()``): it
    /// shows a frame, whichever thread drew it.
    var firstFrameReported = false
    /// The grid that last went to the program from this view (``TerminalSurfaceView/gridGoes(_:)``).
    var sentGrid: TerminalGridSize?
    /// A zoom moves this terminal's pane, its grid went to a program that cleared its primary screen at the grid
    /// before, and no full-screen program draws: the terminal keeps its last picture for the program's repaint
    /// (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``). Cleared at the zoom's end.
    var keepsForRepaint = false
    #if DEBUG || CMUX_BENCH_HOOKS
    /// Tests: what ``TerminalSurfaceView/aheadIsDrawn`` answers (false: a renderer that never draws the frame of the
    /// size drawn ahead); nil: what Ghostty says.
    var aheadDrawnForTests: Bool?
    /// Tests: what ``TerminalSurfaceView/showsNoFrame`` answers (true: a new terminal before its first frame); nil: what
    /// Ghostty says.
    var showsNoFrameForTests: Bool?
    /// `debug.motion`'s trace: sizes that showed before their PTY had the grid (``TerminalGridAheadTrace``).
    var gridTrace = TerminalGridAheadTrace()
    #endif
}

/// FRAME OWNER REFACTOR S4, cmux-ad m18, m19 (no switch) and m26 (draw ahead): a terminal's bounds change only in the
/// commit that presents a frame drawn at those bounds (``TerminalFramePresenter``). Until that frame is drawn the view keeps
/// its last bounds and frame on the anchor edge, clipped where its pane is smaller and beside the terminal's background
/// where it is larger. In a spring the frame of the next refresh's size is asked one refresh ahead, so it is drawn when that
/// refresh's commit comes. This is Chromium's model: the browser compositor shows a new size only with a frame the
/// renderer submitted for it, and the renderer gets the size before it is needed.
extension TerminalSurfaceView {
    /// Places the surface at `frame` in its host. A new size goes to Ghostty, or is the size drawn ahead for this
    /// refresh, and the view keeps its size, its old frame on the `anchor` edge of `frame`, until its window's commit
    /// shows the frame drawn at the new size with the new bounds. One size waits at a time; the newest goes next.
    func place(_ frame: CGRect, anchor: PaneMotionAnchor) { // perf-hot: 1ms motion-frame (each frame of a key resize)
        guard frameOwnership.embedderPresents, isShown, window != nil, surface != nil else {
            // A size or a scale that waits gives way: the view takes this frame now (hidden, parked, no window).
            let cancels = frameOwnership.inFlight != nil || frameOwnership.scale != nil || frameOwnership.ahead != nil
            if cancels {
                framePresenter?.cancel(self)
                frameOwnership.inFlight = nil
                frameOwnership.ahead = nil
                frameOwnership.pendingAhead = nil
                applyHeldScale()
            }
            if self.frame != frame { self.frame = frame }
            return
        }
        // A new wanted size is a key press's when its host drew it ahead for it (the host's mark goes after this).
        if frameOwnership.wanted?.size != frame.size { frameOwnership.keyResize = keyPressPlacement }
        frameOwnership.wanted = frame
        // A picture kept for a program's repaint stays on the top edge (``keepAtTopForRepaint()``).
        frameOwnership.anchor = frameOwnership.keepsForRepaint ? .top : anchor
        guard frameOwnership.inFlight == nil else { return keepOrigin() }
        guard frame.size != bounds.size else {
            if self.frame != frame { self.frame = frame }
            return
        }
        // Read before a size drawn ahead is taken (T-KEYS 3): with nothing shown there is no frame to wait for, and a
        // size drawn ahead would wait for a pass that only a shown frame needs (KeyResizeKeyTurnSurfaceTests, red at
        // 81ddc591ed1: the press's grid went after the spring and the surface rested at its first-refresh size).
        let state = hostFrame(present: false)
        guard state != GHOSTTY_HOST_FRAME_NONE, state != GHOSTTY_HOST_FRAME_HIDDEN else {
            // Nothing shown, or nothing drawn while hidden: nothing to keep; the frame that comes fits these bounds.
            frameOwnership.ahead = nil
            self.frame = frame
            if state == GHOSTTY_HOST_FRAME_NONE { framePresenter?.watch(self) }
            return
        }
        // The size its spring gave it at the last refresh: Ghostty has drawn it, or draws it now.
        if let ahead = frameOwnership.ahead {
            frameOwnership.ahead = nil
            if ahead == frame.size, let presenter = framePresenter {
                frameOwnership.inFlight = ahead
                keepOrigin()
                presenter.request(self)
                return
            }
        }
        requestWantedFrame()
    }

    /// Asks Ghostty for a frame at the wanted size, keeps the view's size and waits for its window's commit.
    func requestWantedFrame() { // perf-hot: 1ms motion-frame (each frame of a key resize)
        guard frameOwnership.embedderPresents, let wanted = frameOwnership.wanted else { return }
        guard isShown, let presenter = framePresenter else {
            // Not shown (or no window): nothing to keep; the view takes the size and the scale it wants now.
            applyHeldScale()
            if frame != wanted { frame = wanted }
            return
        }
        guard wanted.size != bounds.size else {
            if frame != wanted { frame = wanted }
            return
        }
        frameOwnership.ahead = nil
        frameOwnership.inFlight = wanted.size
        // `ghostty_surface_set_size` at the asked size, and the grid report as for any new size.
        updateSurfaceSize()
        keepOrigin()
        // No size waits for its program (``TerminalFramePresenter``): the frame Ghostty draws at this size shows with its
        // bounds in the first pass that finds it, whatever asked the size (a key, a drag, a split, a close, a zoom) and
        // whatever draws the screen. A full-screen program's last picture shows at the new size, clipped or padded, until
        // the program draws at the grid that went with the size.
        presenter.request(self)
    }

    /// Its pane's spring gives this view `size` at the next refresh (``TerminalHostView`` `drawAhead(nextHostSize:)`): the
    /// size goes to Ghostty after this turn's pass, so the renderer draws it during the refresh. Hidden or parked: nothing.
    func drawAhead(_ size: CGSize) { // perf-hot: 1ms motion-frame (each frame of a key resize)
        guard frameOwnership.embedderPresents, isShown, let presenter = framePresenter, size.width >= 1, size.height >= 1,
              size != (frameOwnership.wanted?.size ?? bounds.size) else { return }
        frameOwnership.pendingAhead = size
        presenter.drawAhead(self)
    }

    private var keyPressPlacement: Bool { (superview as? TerminalHostView)?.aheadOfKeyResize == true }

    /// Nothing of this terminal shows yet: a new terminal before its first frame. Ghostty shows that frame itself, in its
    /// layer's next display pass, at the size it has then, whatever the view's bounds are; only a terminal that shows a
    /// frame keeps a frame of another size for its window's commit. So a size given ahead of the bounds now would be the
    /// first frame's size: the new terminal's first picture, drawn for the next layout, in the bounds of this one (a
    /// second split that came before the first split's new terminal had shown: its first picture had the height after
    /// the second split in the pane of the first, until the second split showed).
    var showsNoFrame: Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        if let unshown = frameOwnership.showsNoFrameForTests { return unshown }
        #endif
        return hostFrame(present: false) == GHOSTTY_HOST_FRAME_NONE
    }

    /// Sends `pendingAhead` to Ghostty after this turn's pass unless a size is still in flight. `unshown`: nothing of
    /// this terminal shows yet (``showsNoFrame``, read by the caller): no size goes ahead of its bounds, and its
    /// first frame fits them. The size is dropped; the terminal's next placement asks its own.
    func applyAhead(unshown: Bool) { // perf-hot: 1ms motion-frame (each frame of a key resize, after the pass)
        guard let size = frameOwnership.pendingAhead else { return }
        frameOwnership.pendingAhead = nil
        guard !unshown, surface != nil, isShown, frameOwnership.inFlight == nil, size != bounds.size,
              size != frameOwnership.wanted?.size else { return }
        let pixels = convertToBacking(size)
        guard pixels.width >= 1, pixels.height >= 1 else { return }
        let replacing = frameOwnership.ahead != nil
        frameOwnership.ahead = size
        updateSurfaceSize(drawingAhead: true, replacingAhead: replacing)
    }

    /// A frame just landed short of the wanted size and its spring gave it the next refresh's size this turn: that size
    /// goes to Ghostty after the pass (``applyAhead(unshown:)``), and no request for the size wanted now goes before it.
    /// A request now is drawn for a refresh whose layout already wants the next size, so the spring stayed a refresh
    /// behind from its first late frame on (review of 5840aea3a603, P1 #1).
    var drawsAheadAfterLanding: Bool {
        guard let next = frameOwnership.pendingAhead, isShown, frameOwnership.inFlight == nil else { return false }
        return next != bounds.size && next != frameOwnership.wanted?.size
    }

    /// Hidden or parked: nothing is drawn ahead (rule 3). Shown again, Ghostty gets the view's size back
    /// (`updateSurfaceSize`), so the show's present (``requestPresentIfNeeded()``) never shows a frame drawn at the next
    /// refresh's size in the view's bounds (review of 5840aea3a603, P2 #3); the next layout asks for its own size.
    func dropAheadForHide() {
        frameOwnership.ahead = nil
        frameOwnership.pendingAhead = nil
    }

    /// Its pane's hold ended and the final placement did not take the size drawn ahead (the spring ended elsewhere): Ghostty
    /// goes back to the view's size (``TerminalHostView`` `placeSurface`). Only then: while the hold runs, the next layout
    /// takes it, whenever its refresh comes.
    func dropAhead() {
        frameOwnership.pendingAhead = nil
        guard frameOwnership.ahead != nil else { return }
        frameOwnership.ahead = nil
        updateSurfaceSize()
    }

    /// Inside the commit: the view takes the size Ghostty's shown frame has, on the anchor edge of the wanted frame,
    /// and its layer the same geometry (a held display scale included) in this commit. Returns whether it wants
    /// another size since.
    func landRequestedFrame() -> Bool { // perf-hot: 1ms motion-frame (each frame of a key resize, under the CA lock)
        applyHeldScale()
        guard let size = frameOwnership.inFlight, let wanted = frameOwnership.wanted else { return false }
        frameOwnership.inFlight = nil
        let target = Self.anchoredFrame(size: size, in: wanted, anchor: frameOwnership.anchor)
        frameOwnership.landing = true
        frame = target
        frameOwnership.landing = false
        // AppKit may sync a layer's geometry at its next display cycle; this commit is past it.
        layer?.frame = target
        return size != wanted.size
    }

    /// `ghostty_surface_host_frame`: what Ghostty can show for the size it was asked; with `present`, a drawn frame
    /// becomes the layer's contents in the open transaction.
    func hostFrame(present: Bool) -> ghostty_host_frame_e {
        guard let surface else { return GHOSTTY_HOST_FRAME_NONE }
        return ghostty_surface_host_frame(surface, present)
    }

    /// The commit that changed the shown size is done: frames at that size go to the screen off the main thread again.
    func hostFrameCommitted() { if let surface, frameOwnership.embedderPresents { ghostty_surface_host_frame_committed(surface) }; TerminalFirstFrame.commitReported(self) }

    /// A window change: a size that waits takes its bounds now, through the usual path, and a held
    /// scale goes to the layer.
    func releaseFrameOwnership() {
        guard frameOwnership.embedderPresents else { return }
        framePresenter?.cancel(self)
        flushRevealRedraws()
        applyHeldScale()
        frameOwnership.ahead = nil
        frameOwnership.pendingAhead = nil
        guard frameOwnership.inFlight != nil, let wanted = frameOwnership.wanted else { return }
        frameOwnership.inFlight = nil
        if frame != wanted { frame = wanted }
    }

    /// A new display scale `backing` while its window's commit owns this terminal's frame, and its layer shows a
    /// frame: the layer keeps the scale of that frame and takes `backing` in the commit that shows the frame drawn at
    /// it (``landRequestedFrame()``), so no commit shows a frame at another scale than its own. Returns whether it
    /// holds the scale; if not, the caller gives it to the layer now (nothing shown or hidden: the next frame fits it).
    func holdsScale(_ backing: CGFloat) -> Bool {
        guard frameOwnership.embedderPresents, isShown, let layer, layer.contentsScale != backing else {
            frameOwnership.scale = nil
            return false
        }
        let state = hostFrame(present: false)
        guard state != GHOSTTY_HOST_FRAME_NONE, state != GHOSTTY_HOST_FRAME_HIDDEN else {
            frameOwnership.scale = nil
            return false
        }
        frameOwnership.scale = backing
        return true
    }

    /// After a new display scale or a reveal went to Ghostty while its window's commit owns this terminal's frame:
    /// a pixel size the shown frame does not have waits for the commit that presents its frame with its geometry (a
    /// request that waits already carries it); with nothing to replace, a held scale goes to the layer now.
    func requestPresentIfNeeded() {
        guard frameOwnership.embedderPresents else { return }
        guard isShown, let presenter = framePresenter else { return applyHeldScale() }
        guard !presenter.isWaiting(self) else { return }
        switch hostFrame(present: false) {
        case GHOSTTY_HOST_FRAME_READY, GHOSTTY_HOST_FRAME_READY_PROGRAM, GHOSTTY_HOST_FRAME_PENDING, GHOSTTY_HOST_FRAME_HELD:
            presenter.request(self)
        default:
            applyHeldScale()
        }
    }

    /// After the presenter landed this terminal's frame, outside the Core Animation lock: the copy-mode cursor box
    /// follows the new size (it reads Ghostty under the terminal's lock, so never inside the lock span), the grid that size
    /// fits goes to the PTY owner unless it has it (`updateSurfaceSize`: a key spring's or a drag's size reported its grid
    /// when it went to Ghostty).
    func frameDidLand() {
        presentation.didCommitFrame(size: bounds.size, scale: resolvedBackingScale, generation: frameOwnership.resizeGeneration)
        copyMode.syncCursor()
        updateSurfaceSize()
        resolveRevealRedraws()
    }

    /// A size went to Ghostty whose frame has not shown yet: its window's commit waits for it (``place(_:anchor:)``,
    /// ``requestPresentIfNeeded()``).
    var awaitsSizedFrame: Bool {
        isShown && (frameOwnership.inFlight != nil || framePresenter?.isWaiting(self) == true)
    }

    /// Shown again while Ghostty leaves new sizes to cmux: its commit is reported once its frame shows.
    func frameOwnershipDidReveal() {
        guard frameOwnership.embedderPresents else { return }
        framePresenter?.watch(self)
    }

    var framePresenter: TerminalFramePresenter? { window.map(TerminalFramePresenter.forWindow) }

    /// Made: Ghostty leaves every new host size to this view's window commit, for the surface's whole life. The mode
    /// starts with every frame going through main until a commit is reported (the presenter watches it once it has a
    /// window, ``frameOwnershipDidReveal()``).
    func ownFramesByCommit() {
        guard let surface, !frameOwnership.embedderPresents else { return }
        frameOwnership.embedderPresents = true
        ghostty_surface_set_host_present(surface, GHOSTTY_HOST_PRESENT_EMBEDDER)
        framePresenter?.watch(self)
    }

    /// The layer takes the display scale it held for its frame (``holdsScale(_:)``). The layer has no implicit
    /// animations, and inside the presenter's lock span no transaction may begin or commit: a plain property set.
    private func applyHeldScale() {
        guard let scale = frameOwnership.scale else { return }
        frameOwnership.scale = nil
        layer?.contentsScale = scale
    }

    /// A zoom keeps this view's last picture for its program's repaint from now
    /// (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``): the kept frame goes to the top edge of the wanted frame
    /// and stays on it until its new size shows. A pane's content rides its pane's top leading corner while the pane
    /// grows, and the picture stood on that corner of its terminal's area before the zoom, so that edge is where it
    /// stood, for a pane anywhere in its layout. The bottom edge (``motionAnchor(for:)``: a terminal that gets rows
    /// with its cursor on its last row) is right for a frame that its new size replaces in the same commit. Kept
    /// through a zoom it put the picture lower than the pane's clip reached at the zoom's begin, and the pane's upper
    /// part showed the terminal's background with no text (seen on film, 2026-12-08: the upper of two panes, zoomed
    /// over a program that clears and repaints late, showed its kept picture in its lower half only).
    func keepAtTopForRepaint() {
        frameOwnership.anchor = .top
        if frameOwnership.inFlight != nil { keepOrigin() }
    }

    /// While a size waits, the kept frame rides the wanted frame's anchor edge (the host's area moves on).
    private func keepOrigin() {
        guard let wanted = frameOwnership.wanted else { return }
        let origin = Self.anchoredFrame(size: bounds.size, in: wanted, anchor: frameOwnership.anchor).origin
        if frame.origin != origin { setFrameOrigin(origin) }
    }

    /// A frame of `size` on `anchor`'s edge of `area` (the host is not flipped: its top is `maxY`), leading-aligned.
    static func anchoredFrame(size: CGSize, in area: CGRect, anchor: PaneMotionAnchor) -> CGRect {
        let y = anchor == .bottom ? area.minY : area.maxY - size.height
        return CGRect(x: area.minX, y: y, width: size.width, height: size.height)
    }
}
