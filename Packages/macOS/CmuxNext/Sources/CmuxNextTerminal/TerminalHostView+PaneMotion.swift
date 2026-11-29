public import AppKit
public import CmuxNextDesign

/// A person's divider or edge drag (`ScreenContentView+ResizeGesture`, cmux-ad m14) is told to the host, which outlives a
/// surface swap: the surface it shows follows the drag, and so does one installed during the drag (a replay's
/// `TerminalSession.swapSurface`: a surface joins its new host's drag, ``TerminalSurfaceView`` `viewWillMove(toSuperview:)`).
extension TerminalHostView: PaneResizeGestureFollowing {
    public func paneResizeGestureDidChange(active: Bool) {
        guard followsResizeGesture != active else { return }
        followsResizeGesture = active
        current?.followResizeGesture(active)
    }

    /// The pointer let go: the surface's newest drag grid goes to its program in this turn (``TerminalGridReporter/release()``).
    public func paneResizeGestureReleased() {
        guard followsResizeGesture else { return }
        current?.gridReports.release()
    }

    /// A drag's start finds the host in its window's list (``PaneResizeGestureFollowers``).
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        paneResizeGestureFollowerWillMove(toWindow: newWindow)
    }

    /// Out of its window no drag's end may reach it (its layout root can go first): a surface it shows later follows none.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // In a window the host knows the pane it is in: a pane whose ground a view above paints gets none here, and a
        // host that gave its ground to an owner that is not above it now paints its own again. A host over a floating
        // pane's solid card paints for that card (`hasSolidGroundUnder`).
        guard window != nil else {
            followsResizeGesture = false
            return
        }
        let owner = paneGroundOwner
        if owner?.ownsContentGround == true || owner?.hasSolidGroundUnder == true || ownedGround != nil { paintGround() }
    }
}

/// FRAME OWNER REFACTOR S3 and cmux-ad m18: in a keyboard resize the terminal host is a container that follows its pane
/// in every frame: the pane's content area gives it its bounds each frame, so the terminal's own ground, padding,
/// scroller and overlays cover the whole pane and the window's shell never shows inside it. The surface follows too: it
/// takes the area it shows in, in every frame
/// (``followedSurfaceFrame(in:)``), and draws the grid that size fits (Ghostty's reflow preview re-wraps the text at it);
/// the PTY gets the view's grid coalesced (``TerminalSurfaceView`` `updateSurfaceSize`), and the window's commit presents
/// each size's frame. No key hold is left (m18), and no switch (m19).
extension TerminalHostView: PaneMotionHoldFollowing {
    public func followPaneMotion(_ hold: PaneMotionHold?, heldSize: CGSize?) {
        // The end of a followed hold: its last size drawn ahead goes at the final placement unless that placement takes it.
        if hold == nil, followedHold != nil { (dropsAheadAtRest, aheadOfKeyResize, aheadRestBasis) = (true, true, nil) }
        followedHold = hold.map { ($0, heldSize ?? bounds.size) }
        needsLayout = true
    }

    /// Shown during its pane's key hold (a tab switch to a parked terminal): it follows the pane from this frame.
    public override func viewDidUnhide() {
        super.viewDidUnhide()
        (superview as? PaneContentAreaView)?.followerDidShow()
    }

    /// The host size a pane spring's size change is measured against (``TerminalSurfaceView`` `restSize`): while it
    /// follows a hold, the size it had when the hold began (what the pane's rest size change is measured from), else its
    /// size now.
    var paneMotionBasisSize: CGSize { followedHold?.heldSize ?? bounds.size }

    /// Whether the surface takes the area it shows in, in every frame (cmux-ad m14 and m18): the host follows its pane
    /// through a key resize. The surface then holds no size (``TerminalSurfaceView`` `restAt`), and its reflow preview
    /// stays on, so each frame draws the grid its size fits with the cursor row in view.
    var surfaceFollowsArea: Bool { followedHold != nil }

    /// Draw ahead (cmux-ad m26): its pane's spring gives the host `nextHostSize` at the next refresh. The surface asks
    /// Ghostty for the size it will take then, after this refresh's commit, so that frame is drawn when it is needed.
    public func drawAhead(nextHostSize: CGSize) { // perf-hot: 1ms motion-frame
        guard surfaceFollowsArea, let current else { return }
        current.drawAhead(surfaceSize(forHostSize: nextHostSize))
    }

    /// Draw ahead of the follow (T-KEYS 3): a key press's first refresh hands this host its pane's hold at `nextHostSize`.
    /// The surface asks Ghostty for the size it takes then, in the key's turn (a key press: with its grid to the program,
    /// ``aheadOfKeyResize``; a snap: render only), so the frame that shows the press has it drawn. A follow that does not
    /// begin leaves it to the next placement at rest, which drops it unless it takes it (``dropsAheadAtRest``).
    public func drawAheadOfFollow(nextHostSize: CGSize, keyPress: Bool) {
        guard !surfaceFollowsArea, !isHidden, let current else { return }
        aheadOfKeyResize = keyPress
        current.drawAhead(surfaceSize(forHostSize: nextHostSize))
        dropsAheadAtRest = true
        aheadRestBasis = bounds.size
    }

    /// The snap this host's size was drawn ahead for showed: a size its placement did not take (the snap showed this host
    /// at its old size) goes at the next layout.
    public func aheadOfFollowShown() {
        showsKeySnap = false
        guard dropsAheadAtRest, aheadRestBasis != nil else { return }
        aheadRestBasis = nil
        needsLayout = true
    }

    /// A key press's snap (Reduce Motion, RESIZE P0 20) waits while the surface waits for its program's redraw at the
    /// grid that went with the size drawn ahead for it (``TerminalSurfaceView/aheadAwaitsProgram(refreshesWaited:)``), so
    /// the pane never shows its new size with the program's old picture. A snapped split's, close's or zoom's size
    /// (render only) never waits.
    public func aheadOfFollowAwaitsContent(refreshesWaited: Int) -> Bool {
        guard aheadOfKeyResize, !isHidden, let current else { return false }
        return current.aheadAwaitsProgram(refreshesWaited: refreshesWaited)
    }

    /// A key press's held snap shows in this turn (RESIZE P0 21): its wait for the program's redraw was the snap's, so
    /// the placement it makes now does not hold the surface again (``TerminalSurfaceView/programHoldTicks``): the snap's
    /// commit shows the surface at the pane's new size, with the redraw or the size only. A snap of no key press (a
    /// split's, close's or zoom's) holds nothing.
    public func aheadOfFollowWillShow() {
        if aheadOfKeyResize { showsKeySnap = true }
    }

    /// Whether the host is in a content area that holds for a key resize and will hand it the follow in the area's next
    /// layout pass (a parked tab shown mid-hold: its surface is shown, and joins, a pass before that).
    var joinsAreaKeyHold: Bool { followedHold == nil && (superview as? PaneContentAreaView)?.hold != nil }

    /// The surface's frame while the host follows its pane: the area it shows in (less a legacy scroller's strip),
    /// whatever hold it has. Each frame draws the grid its size fits (the reflow preview), and the reflow keeps a low
    /// prompt's cursor row in view, so no hold keeps it there (F2: a bottom hold at the final size made the surface taller
    /// than its pane and cut its top rows).
    func followedSurfaceFrame(in area: CGRect) -> CGRect { // perf-hot: 4ms motion-frame
        CGRect(x: area.minX, y: area.minY, width: max(0, area.width - scrollerWidth), height: area.height)
    }
}
