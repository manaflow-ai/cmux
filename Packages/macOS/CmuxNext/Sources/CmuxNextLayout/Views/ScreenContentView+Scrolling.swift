import AppKit
import CmuxNextDesign

/// Column strip scrolling. Every rule lives in `ColumnScrollState.reduce`
/// (plans/cmux-next/column-scroll.md); this extension feeds it model snapshots,
/// trackpad gestures and wheel notches, and applies its effects.
extension ScreenContentView {
    /// The strip the reducer sees now; nil on a split screen. A scroll area's panes stand where the area's own
    /// camera comes to rest (its target, which `syncAreas` sets before the strip's sync), not where its spring
    /// shows them now: the outer reveal sees the final inner position (scroll-areas-DESIGN.md K2). Read at the
    /// presented offset, a pane its area was still bringing in gave the strip only the cut part at the window's
    /// edge, and the strip's camera stopped there. With every area at rest this is `geometry`.
    private var strip: ColumnStrip? {
        let rest = areaScrolls.mapValues(\.state.spring.target)
        let frames = rest == areaOffsets ? geometry : baseGeometry.shiftingAreas(rest).shiftingRows(rowOffsets)
        return ColumnStrip(layout: layout, geometry: frames, gap: context.style.stripGap)
    }

    /// Feeds the layout, geometry and focus to the reducer and presents once.
    /// Returns true if the spring needs frames. A reveal that snaps (animation off,
    /// Reduce Motion) shows the `auto` scrollbar like the spring frames it
    /// replaces, only when `showsScrollbarOnSnap`: the caller passes false
    /// for a window resize, launch, or a view out of its window.
    @discardableResult
    func syncScroll(focused: PaneID?, source: ColumnFocusSource, mode: CenterFocusedColumn, animated: Bool, stripAnimated: Bool? = nil, reveals: Bool = true,
                    showsScrollbarOnSnap: Bool = false) -> Bool {
        lastFocused = focused
        // The first scroll sync after a structural change is that change's: its cameras take their places with it.
        let structural = scrollSyncIsStructural
        scrollSyncIsStructural = false
        let animate = animated && !context.reduceMotion && bounds.width > 0
        let animateStrip = (stripAnimated ?? animated) && !context.reduceMotion && bounds.width > 0
        // Inner first (scroll-areas-DESIGN.md K2): areas, then rows, then the strip.
        let areasNeedFrames = syncAreas(focused: focused, source: source, animated: animate, reveals: reveals)
        let rowsNeedFrames = syncRows(focused: focused, source: source, animated: animate, glides: !structural, reveals: reveals) || areasNeedFrames
        scrollState.mode = mode
        guard let strip else {
            if !zoomed, bounds.width > 0, bounds.height > 0 {
                if scrollState.isGestureActive {
                    scrollState = ColumnScrollState()
                    scrollState.mode = mode
                }
                let implicit = ColumnStrip(
                    columns: [.init(id: ColumnID("implicit:\(screenID.rawValue)"), frame: CGRect(origin: .zero, size: bounds.size),
                                    panes: layout.panes, paneFrames: geometry.panes)],
                    viewportWidth: bounds.width, contentWidth: bounds.width, gap: context.style.stripGap
                )
                _ = scrollState.reduce(.sync(implicit, focused: focused, source: source, animated: false, reveals: false))
                scrollState.spring.snap(to: 0)
            } else {
                scrollState = ColumnScrollState()
                scrollState.mode = mode
            }
            settleCarried()
            applyPresentation()
            // Resetting the camera can start a carried pane off screen. Keep its spring
            // ticking while this workspace stays visible (Lucas 2026-10-19).
            return hasMotion || rowsNeedFrames
        }
        let effects = scrollState.reduce(.sync(strip, focused: focused, source: source, animated: animateStrip, reveals: reveals,
                                               anchor: ScreenDividers(screen: self).dragAnchorColumn))
        settleCarried()
        if effects.snapped && showsScrollbarOnSnap { scrollbarFlash = true }
        let needsFrames = apply(effects, presents: true)
        return needsFrames || hasMotion || rowsNeedFrames
    }

    /// Centers the column holding `pane` once, or with `reveal` scrolls it the least into view (cx-27j7). Returns true if the spring needs frames.
    @discardableResult
    func center(_ pane: PaneID, animated: Bool, reveal: Bool = false) -> Bool {
        scrollbarFlash = true
        return apply(scrollState.reduce(reveal ? .reveal(pane, animated: animated && !context.reduceMotion) : .center(pane, animated: animated && !context.reduceMotion)))
    }

    /// Lands every camera of the screen (the strip's, each row column's, each scroll area's, the canvas's) at its
    /// target now. A screen a switch hides gets no frames while hidden, and a switch shows a screen at rest: a camera
    /// left mid-spring went on from the middle of its way after the screen showed again. Not ``settleMotion()``'s
    /// job: a workspace that hides keeps its camera springs (Lucas 2026-10-19). A camera a gesture holds is the
    /// person's and stays.
    func settleCameras() {
        settleCanvasCamera()
        var landed = false
        if !isUserScrolling, scroll.value != scroll.target || scroll.velocity != 0 {
            scroll.snap()
            landed = true
        }
        for id in Array(rowScrolls.keys) {
            guard let state = rowScrolls[id]?.state, !state.isGestureActive,
                  state.spring.value != state.spring.target || state.spring.velocity != 0 else { continue }
            rowScrolls[id]?.state.spring.snap()
            landed = true
        }
        for id in Array(areaScrolls.keys) {
            guard let state = areaScrolls[id]?.state, !state.isGestureActive,
                  state.spring.value != state.spring.target || state.spring.velocity != 0 else { continue }
            areaScrolls[id]?.state.spring.snap()
            landed = true
        }
        guard landed else { return }
        if !rowScrolls.isEmpty || !areaScrolls.isEmpty { refreshRowShift() }
        applyPresentation()
        // A scroll that came to rest tells the model its leading column, as from the frame it lands in (`step`).
        if reportScrollOnSettle, !isUserScrolling {
            reportScrollOnSettle = false
            reportLeadingColumn()
        }
    }

    var acceptsHorizontalScroll: Bool { geometry.isColumns && geometry.maxOffset > 0.5 }

    /// A horizontal scroll at `localPoint` scrolls the strip only over its
    /// uncovered range; over a docked column it stays with the pane.
    func acceptsHorizontalScroll(at localPoint: NSPoint) -> Bool {
        acceptsHorizontalScroll && uncoveredRect.contains(localPoint)
    }

    /// A scrollbar track click: rest on `offset` (ColumnScrollEvent.page).
    func page(to offset: CGFloat) {
        scrollbarFlash = true
        apply(scrollState.reduce(.page(to: offset, animated: !context.reduceMotion)))
    }

    func beginUserScroll() {
        scrollState.reduce(.gestureBegan)
    }

    func userScroll(deltaX: CGFloat, timestamp: TimeInterval) {
        scrollState.reduce(.gestureChanged(deltaX: deltaX, time: timestamp))
        scrollbarFlash = true
        presentPan()
    }

    /// Ends a trackpad gesture: projects the fling and springs to a snap point.
    func endUserScroll(timestamp: TimeInterval) {
        scrollbarFlash = true
        // The landing presents the strip (now, or on the fling's frames): nothing waits for a tick.
        frameInput.panPresentationPending = false
        apply(scrollState.reduce(.gestureEnded(time: timestamp, animated: !context.reduceMotion)))
    }

    /// One mouse wheel notch: move to the adjacent snap point.
    func discreteScroll(direction: Int) {
        scrollbarFlash = true
        apply(scrollState.reduce(.wheel(direction: direction, animated: !context.reduceMotion)))
    }

    @discardableResult
    private func apply(_ effects: ColumnScrollEffects, presents: Bool? = nil) -> Bool {
        if effects.reportOnSettle { reportScrollOnSettle = true }
        if presents ?? !effects.needsFrames { applyPresentation() }
        if let pane = effects.focus {
            lastFocused = pane
            context.model.focus(pane, source: .scroll)
        }
        if !effects.needsFrames && reportScrollOnSettle {
            reportScrollOnSettle = false
            reportLeadingColumn()
        }
        return effects.needsFrames
    }

    func reportLeadingColumn() {
        guard geometry.isColumns,
              let index = ColumnStripGeometry.leadingColumnIndex(frames: geometry.orderedColumnFrames, offset: scroll.value, gap: context.style.stripGap, outerGap: context.style.stripOuterGap)
        else { return }
        context.model.reportScroll(screen: screenID, leadingColumn: geometry.columnOrder[index])
    }
}
