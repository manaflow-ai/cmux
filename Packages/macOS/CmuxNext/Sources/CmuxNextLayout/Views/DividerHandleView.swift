import AppKit
import CmuxNextDesign
import QuartzCore

/// Draggable handle for a split divider, a column's trailing edge or the gap
/// between two rows. The frame is the hit area; a thin line is drawn in its
/// center for splits.
final class DividerHandleView: NSView, KeyNeutralPressTarget {
    enum Kind: Hashable {
        case split(SplitID)
        case columnEdge(ColumnID)
        /// The gap below `RowID` in its column (plans/cmux-next/rows.md Z1).
        case rowEdge(ColumnID, RowID)
    }

    /// Every pointer event carries the modifier keys held (resize-modifiers.md).
    enum DragEvent {
        case began(NSPoint, NSEvent.ModifierFlags)
        case moved(NSPoint, NSEvent.ModifierFlags)
        case ended(NSPoint, NSEvent.ModifierFlags)
        /// A modifier key went down or up mid-drag, with no pointer move.
        case modifiersChanged(NSEvent.ModifierFlags)
        /// Escape mid-drag: the drag goes back to where it began; the release that follows is ignored.
        case cancelled
        case doubleClick
    }

    /// A rename of its column, row or split (the daemon's echo of a stand-in's id) keeps the view and its moves.
    private(set) var kind: Kind { didSet { applyIdentity() } }
    private(set) var axis: SplitAxis
    /// The screen sets it on every sync (a focus move too): only a new thickness moves the line.
    var lineThickness: CGFloat = 1 { didSet { if lineThickness != oldValue { needsLayout = true } } }
    /// Draws the split line at rest. Off while panes have a border (the
    /// borders separate them); hover and drag still show the line.
    var showsIdleLine = true {
        didSet { if showsIdleLine != oldValue { applyColors() } }
    }
    /// Shows the line on hover and while dragging. Off under
    /// `layout.paneSeparation` none: the resize cursor is the only cue.
    var showsActiveLine = true {
        didSet { if showsActiveLine != oldValue { applyColors() } }
    }
    /// Shell Islands split handle: never paints an idle divider bar (even when vertical gap is 0 pt or theme sets splitDivider),
    /// and caps the hover/drag cue to a crisp centered 2 pt capsule line.
    var isShellIslandSplit = false {
        didSet { if isShellIslandSplit != oldValue { needsLayout = true; applyColors() } }
    }
    var onDrag: ((DragEvent) -> Void)?
    /// The right-click menu of a split's divider (Insert New, Hide or Show Divider); nil: none.
    var contextMenu: (() -> NSMenu?)?
    /// The screen's uncovered rect and this handle's scroll area window when it was last placed
    /// (`applyPresentation`): its hidden state and cursor clip follow from them and the frame, so
    /// equal ones skip the work.
    var placedClips: [CGRect?]?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ResizeBands.register(self) // the divider has priority over a scroller's knob under it
    }

    let line = CALayer()
    /// Centered tactile grab pill shown on hover/drag inside Shell / Connected Tab Sheet moats.
    let islandPill = CALayer()
    /// The accent band over the line while hovered or dragged (`DividerGlowBand`).
    let glow = DividerGlowBand()
    private(set) var isHovered = false { didSet { if isHovered != oldValue { applyColors() } } }
    var isDragging = false { didSet { applyColors() } }
    /// Hovered or dragged with a line shown.
    private var isActive: Bool { (isHovered || isDragging) && showsActiveLine }
    /// Escape and modifier keys while a drag runs: this handle is never first responder, so it
    /// would hear neither. Installed on the press, removed when the drag ends.
    private var keyMonitor: Any?
    private var dragFocusObservers: [NSObjectProtocol] = []

    init(kind: Kind, axis: SplitAxis) {
        self.kind = kind
        self.axis = axis
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(line)
        islandPill.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(islandPill)
        layer?.addSublayer(glow.layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        applyIdentity()
        applyColors()
    }

    /// The view of `kind` now: the screen wires its drag and menu again (`ScreenContentView.wire`).
    func rename(to kind: Kind) { self.kind = kind }

    private func applyIdentity() {
        switch kind {
        case .split(let split):
            setAccessibilityLabel(LayoutStrings.dividerAccessibility)
            setAccessibilityIdentifier("cmux.pane.divider.\(split.rawValue)")
        case .columnEdge(let column):
            setAccessibilityLabel(LayoutStrings.columnEdgeAccessibility)
            setAccessibilityIdentifier("cmux.pane.columnEdge.\(column.rawValue)")
        case .rowEdge(let column, let row):
            setAccessibilityLabel(LayoutStrings.rowEdgeAccessibility)
            setAccessibilityIdentifier("cmux.pane.rowEdge.\(column.rawValue).\(row.rawValue)")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }

    func setAxis(_ axis: SplitAxis) {
        guard self.axis != axis else { return }
        self.axis = axis
        needsLayout = true
    }

    /// Layout calls since the handle was made (tests: a focus move lays out no handle, cx-3j8y.2).
    private(set) var layoutCount = 0

    override func layout() {
        super.layout()
        layoutCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let guide = lineFrame
        line.frame = guide
        line.cornerRadius = (isShellIslandSplit || isEdgeHandle || isGapSplit) ? Metrics.capsuleRadius(guide.size) : 0
        let pill = islandPillFrame(along: guide)
        islandPill.frame = pill
        islandPill.cornerRadius = Metrics.capsuleRadius(pill.size)
        CATransaction.commit()
        glow.place(along: guide, vertical: axis == .horizontal, thickness: bandThickness)
    }

    /// The lit band lights the line and nothing past it (RESIZE P0 5): a split's line fills the whole gap between its
    /// panes, so a band wider than it lit half a point of each pane in every drag frame (a 1 pt seam beside a page,
    /// whose occlusion hole is the band). As wide as the line, at most the band's core; floating panes, whose splits
    /// draw no line (thickness 0), keep the core over their cards' padding. A column or row edge sits in a gap, not
    /// filling it, so it keeps the full core.
    private var bandThickness: CGFloat {
        guard !isEdgeHandle else { return DividerGlowBand.coreThickness }
        let line = axis == .horizontal ? lineFrame.width : lineFrame.height
        return line > 0 ? min(line, DividerGlowBand.coreThickness) : DividerGlowBand.coreThickness
    }

    /// A column edge sits in a gap and draws only while hovered or dragged.
    private var isColumnEdge: Bool {
        switch kind {
        case .columnEdge: true
        case .split, .rowEdge: false
        }
    }

    private var isRowEdge: Bool {
        if case .rowEdge = kind { return true }
        return false
    }

    private var isEdgeHandle: Bool { isColumnEdge || isRowEdge }

    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        if newSize != old { needsLayout = true }
    }

    /// The part of the superview where the handle may take the pointer; nil for all of it. A strip
    /// divider that runs on under a docked column stops where the dock begins: the views above do not
    /// hide this handle from the screen's hit test, so its whole frame showed a resize cursor over the docked pane.
    /// Read by that hit test (`cursorRectInBounds`, `ScreenDividers`): a new clip invalidates nothing.
    var cursorClip: CGRect?

    /// Where the handle shows its resize cursor, in its own coordinates: its bounds within `cursorClip`.
    var cursorRectInBounds: CGRect {
        guard let cursorClip else { return bounds }
        let rect = bounds.intersection(convert(cursorClip, from: superview))
        return rect.isNull ? .zero : rect
    }

    /// One object per axis: the screen sets it again only when it changes (`ScreenDividerPointer`), and macOS 15's
    /// frame-resize cursors may be a new object at each read.
    var resizeCursor: NSCursor { axis == .horizontal ? Self.columnCursor : Self.rowCursor }
    private static let columnCursor: NSCursor = if #available(macOS 15, *) { .columnResize } else { .resizeLeftRight }
    private static let rowCursor: NSCursor = if #available(macOS 15, *) { .rowResize } else { .resizeUpDown }

    // No tracking area and no cursor rects: AppKit moves a view's tracking areas and cursor rects with its frame, and
    // each move rebuilt the window's structural regions (drag margins and a constraint min-size walk of every view) in
    // that display cycle; a spring or a drag moves dividers in every frame. The screen's one tracking area, which does
    // not move, hit-tests the current handle frames for the hover and the resize cursor (`ScreenDividerPointer`), as
    // Chrome sets the cursor from the hit test of each mouse event (HOT PATH AUDIT frames).

    /// The drawn line in the superview's coordinates. It is native UI that
    /// must show above Chromium pages (an occlusion hole), unlike the rest
    /// of the hit area.
    var lineFrameInSuperview: CGRect {
        // A lit band or island grip pill is wider than a thin line: the page must leave it uncovered.
        var drawn = lineFrame
        if glow.isLit { drawn = drawn.union(glow.extent) }
        if isShellIslandSplit, isActive, !islandPill.frame.isEmpty { drawn = drawn.union(islandPill.frame) }
        return convert(drawn, to: superview)
    }

    /// Hide Divider: no line at rest, whatever the style or a theme's divider color says; hover and
    /// drag still light it, so a hidden divider still shows where it is while it is grabbed.
    var isLineHidden = false {
        didSet { if isLineHidden != oldValue { applyColors() } }
    }
    /// Non-shell wide gap split (only used when not in Shell Islands).
    private var isGapSplit: Bool { !isEdgeHandle && !isShellIslandSplit && lineThickness > Metrics.dividerThickness + 0.5 }

    private var lineFrame: CGRect {
        if isShellIslandSplit { return shellIslandLineFrame }
        // At rest a column edge's line is as thin as a split's (the faint line between panes); hovered or dragged
        // it is the edge line, at least 2 pt, so the edge of a whole column reads as one.
        let t: CGFloat = if isColumnEdge && (isHovered || isDragging) {
            LayoutStyle.columnEdgeLineThickness(dividerThickness: lineThickness)
        } else if isGapSplit {
            Metrics.lineWidth(1.5)
        } else {
            lineThickness
        }
        return switch axis {
        case .horizontal: CGRect(x: (bounds.width - t) / 2, y: 0, width: t, height: bounds.height)
        case .vertical: CGRect(x: 0, y: (bounds.height - t) / 2, width: bounds.width, height: t)
        }
    }

    /// The line's color as drawn now.
    var lineColor: CGColor? { line.backgroundColor }

    /// Whether the native line currently contributes pixels. Edge handles use
    /// a transparent line at rest and only draw while hovered or dragged; the
    /// overlay must not reserve a Chromium occlusion hole for that clear state.
    var isLineVisible: Bool {
        if glow.isLit { return true }
        // Use the presentation color while the hover fade is running. The
        // page must remain covered until the last visible native pixel fades,
        // and uncovered from the first frame of a line fading in (its
        // presentation is still clear when the overlay reports it).
        guard line.opacity > 0.001 else { return false }
        return [line.backgroundColor, line.presentation()?.backgroundColor,
                islandPill.backgroundColor, islandPill.presentation()?.backgroundColor].contains { ($0?.alpha ?? 0) > 0.001 }
    }

    /// Set only by the owning screen's hover pass.
    func setHovered(_ hovered: Bool) { isHovered = hovered }

    /// AppKit sends `cursorUpdate` to the view under the pointer when the pointer crosses any cursor area (a terminal's
    /// I-beam rect beside this handle): the handle on top answers with its resize cursor inside its clip, as its cursor
    /// rect did. It needs no tracking area of its own for that.
    override func resetCursorRects() {
        super.resetCursorRects()
        // In a workspace the screen owns pointer tracking. A window dock's divider sits outside that screen.
        if superview != nil, !(superview is ScreenContentView) { addCursorRect(bounds, cursor: resizeCursor) }
    }

    override func cursorUpdate(with event: NSEvent) {
        guard cursorRectInBounds.contains(convert(event.locationInWindow, from: nil)) else { return super.cursorUpdate(with: event) }
        // An overlay that takes the mouse here (a toast over the divider) is on top: no resize cursor on it.
        if let window, WindowOverlayHost.overlayTakesMouse(in: window, atWindowPoint: event.locationInWindow) { return }
        resizeCursor.set()
        (superview as? ScreenContentView)?.dividerPointer.handleDidShow(resizeCursor)
    }

    /// Leaving the view tree mid-drag: the mouse-up will never arrive here,
    /// so the drag state ends with the view (the screen ends the gesture).
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            isDragging = false
            isHovered = false
            stopKeyMonitor()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A press here drags the divider, also where the handle reaches into the titlebar band:
    /// it never moves the window (`TitlebarDragPolicy`), and its double-click stays its own.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        // Every second click of a run is a double-click: a quick third press (clickCount 3) starts a drag, a fourth
        // equalizes again, so a person double-clicking twice in a row never gets a stray drag in place of the second.
        if event.clickCount >= 2, event.clickCount.isMultiple(of: 2) {
            onDrag?(.doubleClick)
            return
        }
        isDragging = true
        startKeyMonitor()
        onDrag?(.began(event.locationInWindow, event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        // Its time is part of the drag's next step (`ResizeStepTimes`): the frame tick writes the point it keeps.
        let start = ResizeStepTimes.startIfRecording()
        if start != nil { ResizeStepTimes.noteInput(event.timestamp) }
        onDrag?(.moved(event.locationInWindow, event.modifierFlags))
        ResizeStepTimes.recordLive("event", kind: .divider, since: start)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        stopKeyMonitor()
        onDrag?(.ended(event.locationInWindow, event.modifierFlags))
    }

    /// A right-click anywhere in the handle's grab band opens its divider's menu, a hidden divider's too.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isDragging, let contextMenu else { return NSMenu.withoutSystemItems(super.menu(for: event)) }
        return NSMenu.withoutSystemItems(contextMenu())
    }

    override func flagsChanged(with event: NSEvent) {
        guard isDragging else { return super.flagsChanged(with: event) }
        onDrag?(.modifiersChanged(event.modifierFlags))
    }

    /// Escape mid-drag (the key monitor; tests call it directly).
    override func cancelOperation(_ sender: Any?) {
        guard isDragging else { return }
        isDragging = false
        stopKeyMonitor()
        onDrag?(.cancelled)
    }

    private func startKeyMonitor() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isDragging else { return event }
            if event.type == .flagsChanged {
                self.flagsChanged(with: event)
                return event
            }
            // Escape cancels the drag and goes no further; other keys go on as usual.
            if event.keyCode == 53 { self.cancelOperation(nil) }
            return event.keyCode == 53 ? nil : event
        }
        let names: [Notification.Name] = [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification]
        dragFocusObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? NSWindow, noteName = note.name
                MainActor.assumeIsolated { // main-proof: observer on queue: .main
                    if let self, self.dragLostFocus(noteName, target: target) { self.cancelOperation(nil) }
                }
            }
        }
    }

    private func dragLostFocus(_ name: Notification.Name, target: NSWindow?) -> Bool {
        if name == NSApplication.didResignActiveNotification { return true }
        guard let myWindow = window, let target else { return false }
        let inFamily = target === myWindow || target.parent === myWindow || myWindow.parent === target
        return name == NSWindow.didResignKeyNotification ? inFamily : !inFamily
    }

    private func stopKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        for observer in dragFocusObservers { NotificationCenter.default.removeObserver(observer) }
        dragFocusObservers.removeAll()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        if isShellIslandSplit { applyShellIslandColors(); return }
        glow.opacityScale = isGapSplit ? 0.30 : 1
        glow.applyTheme(self)
        // A drag always lights the band, under `layout.paneSeparation` none too (the app's default
        // look): it is the drag's cue, not a separator. Hover lights it only where hover shows a line.
        glow.set(isDragging ? .dragging : isHovered && showsActiveLine ? .hovered : .rest)
        let isEdge = isEdgeHandle
        if isColumnEdge, line.frame != lineFrame { needsLayout = true } // its line widens on hover and drag
        performWithTheme {
            let active = isActive
            let color: NSColor
            if isEdge {
                if active {
                    color = Palette.focusRing.withAlphaComponent(isRowEdge ? 0.6 : 0.45)
                } else if showsIdleLine {
                    // A row or column edge: the split's line at rest, the chrome's one divider.
                    color = Palette.surfaceOverride(.splitDivider) ?? Palette.chromeDivider
                } else {
                    color = .clear
                }
            } else {
                let idle = !isLineHidden && !isGapSplit && (showsIdleLine || Palette.surfaceOverride(.splitDivider) != nil)
                let activeAlpha: CGFloat = isGapSplit ? (isDragging ? 0.22 : 0.12) : 0.6
                color = active ? Palette.focusRing.withAlphaComponent(activeAlpha) : (idle ? (Palette.surfaceOverride(.splitDivider) ?? Palette.chromeDivider) : .clear)
            }
            Motion.feedback.transaction(.hover) {
                line.backgroundColor = color.cgColor
                line.cornerRadius = (isEdge || isGapSplit) ? Metrics.capsuleRadius(line.bounds.size) : 0
                islandPill.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}
