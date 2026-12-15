import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import CmuxVisibleRows

/// A line of the panel: lights on hover (the line only, never the panel) when it has an action and
/// runs it on a click; its buttons light and run their own.
final class SessionInfoLineView: NSView, NSMenuDelegate {
    override var isFlipped: Bool { true }
    var line: SessionInfoLine
    var ink: SessionInfoInk
    var glyph: NSView?
    var grip: SessionInfoGripView?
    /// The grip's box fill: lit only while the pointer is on the grip or it drags.
    let gripFill: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = SessionInfoMetrics.rowRadius
        layer.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        return layer
    }()
    let title = ChromeLabel(labelWithString: "")
    var detail: ChromeLabel?
    var subtitle: ChromeLabel?
    var trailing: ChromeLabel?
    var chevron: NSImageView?
    var meter: SessionInfoMeterView?
    var segmentedMeter: SessionInfoSegmentsView?
    var toggle: NSSwitch?
    var menuButton: SessionInfoButtonView?
    var marksView: SessionInfoMarksView?
    var buttons: [SessionInfoButtonView] = []
    var hovered = false { didSet { paint() } }
    var focused = false { didSet { paint() } }
    /// The pointer is over the grip's own box: only the grip lights, never the line under it.
    var gripHovered = false { didSet { if gripHovered != oldValue { paint() } } }
    var isDragging = false
    var isMenuOpen = false
    var dragStart: NSPoint?
    /// The press began on the grip: its click alone does nothing, as the web panel's handle button.
    var pressedGrip = false
    /// The drawn grip's vertical centre (its title's line), set by ``layout()``.
    var gripMidY: CGFloat?

    init(line: SessionInfoLine, ink: SessionInfoInk) {
        self.line = line
        self.ink = ink
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = SessionInfoMetrics.rowRadius
        layer?.addSublayer(gripFill)
        rebuild()
        paint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Rebuild every value-bearing child from the page model. Rows are keyed by id so this view
    /// survives a model refresh for focus and accessibility, but its children must not retain
    /// values from the previous snapshot (meters, marks, menus and action closures included).

    func matches(line: SessionInfoLine, ink: SessionInfoInk) -> Bool {
        self.line == line && self.ink.colors == ink.colors
    }

    /// Refreshes a keyed native row without leaving any child from the prior page model attached.
    func update(line: SessionInfoLine, ink: SessionInfoInk) {
        self.line = line
        self.ink = ink
        glyph = nil
        grip = nil
        detail = nil
        subtitle = nil
        trailing = nil
        chevron = nil
        meter = nil
        segmentedMeter = nil
        toggle = nil
        menuButton = nil
        marksView = nil
        buttons = []
        isMenuOpen = false
        isDragging = false
        dragStart = nil
        pressedGrip = false
        // The rebuilt grip may sit elsewhere: it lights again only on the pointer's next move into it.
        gripHovered = false
        subviews.forEach { $0.removeFromSuperview() }
        rebuild()
        updateTrackingAreas()
        needsLayout = true
        paint()
    }

    override func layout() {
        layoutLineSubviews()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // A new area sends no Entered for a pointer already inside it, and then no Exited when the
        // pointer leaves: so the line takes the pointer's place now, and an area made with the pointer
        // inside assumes it, or a line rebuilt under the pointer stays lit at rest.
        // Set only on a change: a repaint here would clear a reveal's highlight as its scroll lands.
        let inside = pointerInside
        if hovered != inside { hovered = inside }
        guard line.action != nil || line.reorderable || !line.menu.isEmpty else { return }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if line.reorderable { options.insert(.mouseMoved) }
        if inside { options.insert(.assumeInside) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self))
    }

    var pointerInside: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    // A line scrolled out of the list's realized rows, or whose row is gone, leaves the window: out of it,
    // a line is never lit.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, hovered { hovered = false }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        trackGrip(event)
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        gripHovered = false
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        trackGrip(event)
    }
    /// Lights the grip's box while the pointer is in it.
    func trackGrip(_ event: NSEvent) {
        guard let hit = gripHitRect, window != nil else { return }
        gripHovered = hit.contains(convert(event.locationInWindow, from: nil))
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        focusEnclosingSessionInfoPanel()
        let point = convert(event.locationInWindow, from: nil)
        let reorderable = line.reorderable && line.id != nil
        pressedGrip = reorderable && (gripHitRect?.contains(point) == true)
        // A press anywhere on a reorderable line can start a drag (Lucas, 2026-11-10: "you don't
        // necessarily need to hover on the 6 dot selector"). It becomes a drag only past the 4 pt
        // threshold, so a plain click still folds or runs the line. Buttons, toggles and the menu are
        // their own views and take their presses before this line sees them.
        dragStart = reorderable ? point : nil
        isDragging = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, line.reorderable, let id = line.id else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !isDragging, hypot(point.x - start.x, point.y - start.y) >= 4 {
            isDragging = true
            paint()
            NSCursor.closedHand.set()
        }
    }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let onGrip = pressedGrip
        defer { dragStart = nil; pressedGrip = false; isDragging = false; paint() }
        if isDragging, let id = line.id {
            ink.move(id, self, convert(event.locationInWindow, from: nil))
        } else if inside, !onGrip {
            press()
        }
        ink.flush()
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if showsGrip, let hit = gripHitRect { addCursorRect(hit, cursor: isDragging ? .closedHand : .openHand) }
    }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        // Keyboard focus only (the web's :focus-visible): a click that focuses a header leaves no chevron.
        // The list holds views only near what is in view: a line Tab reaches scrolls into view, so the
        // lines past it are made and Tab can go on to them.
        if accepted, NSApp.isFullKeyboardAccessEnabled {
            focused = true
            scrollToVisible(bounds)
        }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focused = false }
        return resigned
    }

    override func accessibilityPerformPress() -> Bool { press() }

    // Keyboard: with Full Keyboard Access a line with an action is a key view; Space or Return runs it.
    override var acceptsFirstResponder: Bool { line.action != nil }
    override var canBecomeKeyView: Bool { line.action != nil && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: SessionInfoMetrics.rowRadius, yRadius: SessionInfoMetrics.rowRadius).fill() }
    override func keyDown(with event: NSEvent) {
        if SessionInfoKeys.presses(event), press() { return }
        super.keyDown(with: event)
    }

}
